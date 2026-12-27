# DexKit Production Pitfalls, Patterns & Provenance

Detailed implementation patterns distilled from production `libxposed` API 102 modules running
DexKit `2.3.1` on Android 15–17 / HyperOS 4, plus cleanly separated external community references.

---

## 1. Dependency, FlatBuffers ABI & R8 Boundaries

### 1.1 FlatBuffers `FLATBUFFERS_23_5_26` Binary Lock
- DexKit `2.3.0` / `2.3.1` generated FlatBuffers schema classes emit an explicit static guard:
  `invokestatic com/google/flatbuffers/Constants.FLATBUFFERS_23_5_26:()V`.
- Upgrading transitive `com.google.flatbuffers:flatbuffers-java` (for example to `25.2.10`) removes
  `FLATBUFFERS_23_5_26()` and throws `NoSuchMethodError` at runtime when constructing any query.
- Keep FlatBuffers at DexKit's published transitive version (`23.5.26`). Treat it as a documented
  ABI exception in dependency audits rather than forcing it up via Gradle `constraints` or
  `resolutionStrategy`. (AndroidX `emoji2` uses a relocated FlatBuffers copy and upgrades
  independently.)

### 1.2 Upgrade Floor (`2.3.0` → `2.3.1`)
- **Fixed shared thread-pool `SIGABRT` (`2.3.0+`)**: DexKit `2.3.0` fixed a native teardown race
  where tasks held a `shared_ptr` to the shared query scheduler and could drop the last reference
  on a worker thread; teardown now drains in-flight tasks and joins worker threads cleanly.
- **Typed cache keys (`2.3.0+`)**: `DexKitCacheBridge` keys isolate result type and
  class/method/field kind, preventing cross-kind collisions; `CacheBridgeKeys` URL-encodes `:` as
  `%3A`, so package-prefix scans use `dkcb:<packageName>%3A`.
- **New matcher helpers (`2.3.0+`)**: `accessFlags` (raw DEX access bits, distinct from Java
  `modifiers`) and `usingNumbers` data interfaces are available when needed; always bump your
  `matcherSchema` whenever matcher semantics, required keys, or output shape change.

### 1.3 Packaging & R8 Rules
- **Do not add `libdexkit.so` to `META-INF/xposed/native_init.list`**: it exports no `native_init`.
- **Do not use wildcard resource exclusion (`packaging.resources.excludes += "**"`)**: keep
  `merges += "META-INF/xposed/*"` and narrow exclusions so Kotlin/DexKit metadata stays intact.
- **Keep `useLegacyPackaging = false` on `minSdk >= 26`**: allows aligned direct `.so` mapping
  from the APK without extraction overhead.
- **R8**: DexKit bundles its own native-member consumer ProGuard rules. Host reflection targets
  classes inside the **host APK**, so you do not need broad `-keep` rules on your own resolver
  wrapper packages.

---

## 2. Process Isolation vs. In-Host Hot-Reload Loading

### 2.1 Pattern A: Dedicated `:resolver` ContentProvider Process (Recommended for MMKV + Multi-Scope)

When a module uses `DexKitCacheBridge` backed by `MMKV` across multiple hooked system/app scopes:

1. **Why host-side MMKV + CacheBridge leaks ClassLoaders**:
   - `MMKV`'s JNI bridge stores a permanent global reference to `com.tencent.mmkv.MMKV` loaded by the
     current module `ClassLoader` and exposes no `JNI_OnUnload` hook for generation retirement.
   - `DexKitCacheBridge.RecyclableBridge.close()` only moves the wrapper to a weak reference pool;
     only `destroy()` removes strong/weak pool entries permanently.
   - Combined inside API 102 hooked hosts, old `LspModuleClassLoader` generations accumulate until
     LSPosed rejects hot reload at its generation cap.
2. **Isolation & single-process MMKV ownership contract**:
   - Declare an unhooked helper process (e.g., `android:process=":resolver"`, **not** in
     `scope.list`) hosting a `ContentProvider` with strict caller UID/package validation.
   - Keep `MmkvDexKitCache`, `DexKitCacheBridge`, `libdexkit.so`, and stats listeners strictly
     inside `:resolver`.
   - **Never call a scanner from the main UI process** if `:resolver` opens MMKV with
     `MMKV.SINGLE_PROCESS_MODE`: dual-process access silently races MMKV's in-memory CRC/mmap
     state and loads `libdexkit.so` into the UI process. Route all resolution requests (including
     fallback bridges and diagnostics) through `:resolver`'s `ContentProvider`.
   - Return only classloader-neutral strings (`DexMethod`/`DexField` descriptors, class names,
     cache state, schema version, `hostVersionCode`) inside the returned `Bundle`.
   - Never stuff large DexKit caches into `libxposed` `RemotePreferences` (read-only in hooked
     processes and backed by Binder `Bundle` serialization).

### 2.2 Pattern B: In-Host `DexKitBridge` with Private-Copy Reload Fallback

When a lightweight scanner runs `DexKitBridge` directly inside a hooked process (no `MMKV`, plain
atomic JSON/text cache in host `codeCacheDir`):

- During API 102 hot reload, the old generation's `ClassLoader` already mapped
  `base.apk!/lib/<abi>/libdexkit.so`. When the new generation calls `System.loadLibrary("dexkit")`,
  ART throws `UnsatisfiedLinkError` (`already loaded in another ClassLoader` / `no implementation
  found`).
- **Verified loader contract**:
  1. Synchronize native loading under a single per-ClassLoader owner and assert
     `Owner::class.java.classLoader === DexKitBridge::class.java.classLoader`.
  2. On `UnsatisfiedLinkError` matching loader conflict (`("already loaded" || "already opened") &&
     ("classloader" || "class loader")`) or post-load JNI binding failure (`"no implementation
     found"` / `"native method not found"`), locate `libdexkit.so` strictly via
     `(moduleLoader as? BaseDexClassLoader)?.findLibrary("dexkit")` (supporting both `apk!/entry`
     via `ZipFile` and plain extracted files — never guess paths or read the host/plugin APK).
  3. Copy to `File.createTempFile("libdexkit-", ".so", File(hostCodeCacheDir, "<subdir>"))`
     (always **`codeCacheDir`**, never `cacheDir`), call **`check(copy.setReadOnly())`** (required
     by Android 14+ dynamic code loading / SELinux), call `System.load(copy.absolutePath)`, and
     **delete `copy` in `finally`** (`dlopen` retains the live mapping without accumulating temp
     `.so` files across reloads).
  4. Immediately verify `bridge.isValid` after `DexKitBridge.create(apkPath)`; if `!bridge.isValid`,
     call `bridge.close()` and fail fast.
  5. **Share one open `DexKitBridge` across all profiles targeting the same host APK** during a
     cold-miss wave (e.g., multiple SystemUI profiles) instead of opening/parsing the same 30+ MB
     APK 5–7 times back-to-back.

---

## 3. Two-Pass Zero-JNI Cache, Negative Caching & Concurrency Bounds

### 3.1 Two-Pass `DexKitCacheBridge` Transaction (`CACHE_ONLY` → `QUERY`)

```kotlin
// Conceptual contract (inside :resolver)
val appTag = "$packageName:$versionCode:$matcherSchema"
targetLocks.computeIfAbsent(packageName) { ReentrantLock() }.withLock {
    ensureTargetFingerprintCurrent(context, packageName, versionCode, packageInfo)

    // Pass 1: query-free cache read, ZERO System.loadLibrary("dexkit")
    val cached = runCatching {
        DexKitCacheBridge.create(appTag, apkPath).let { bridge ->
            try { bridge.block(Pass.CACHE_ONLY) } finally { bridge.destroy() }
        }
    }
    if (cached.isSuccess) return@withLock cached.getOrThrow()

    // Serialize native scans globally across packages to bound peak RSS & thread fan-out
    nativeQueryPermits.acquireUninterruptibly()
    try {
        DexKitCacheBridge.clearCache(appTag)
        ensureDexKitNativeLoadedOnce()
        DexKitCacheBridge.create(appTag, apkPath).let { bridge ->
            try {
                bridge.withBridge { it.setThreadNum(2) }
                bridge.block(Pass.QUERY)
            } finally {
                bridge.destroy()
            }
        }
    } finally {
        nativeQueryPermits.release()
    }
}
```

Key invariants:
- **Per-package lock (`targetLocks`) + global native scan `Semaphore(1, true)`**: DexKit `2.3.0`'s
  single-query single-flight does not replace package-level atomicity, and a global fair semaphore
  prevents post-OTA boot bursts from holding multiple decompressed 30–50 MB APKs and `8×N` native
  threads inside `:resolver` simultaneously.
- **Explicit `destroy()`**: always prefer `try { ... } finally { bridge.destroy() }` over `use {}`
  on `RecyclableBridge`.
- **Cache-only telemetry**: track `resultCacheHits`, `queryExecutions`, `nativeBridgeCreations`,
  and `nativeLibraryLoads` via a thread-local session attached to one process-wide
  `CacheBridgeListener`; a warm cache hit must report `queries=0, bridges=0, jniLoads=0`.
- **Rethrow fatal VM errors**: never swallow `VirtualMachineError`, `ThreadDeath`,
  `InterruptedException`, or `CancellationException` when catching cache misses.

### 3.2 Optional Keys & Multi-Domain Single-Bridge Presence Markers
- **Why `getMethodOrNull` / `getFieldOrNull` / `getClassOrNull` causes infinite rescan loops**:
  Under DexKit's default `CacheFailurePolicy.NONE`, `CacheBridgeStore.getCachedSingle` does **not**
  write `CACHE_NO_RESULT` when an optional query returns `null`. On the next boot, `Pass.CACHE_ONLY`
  throws `NoSuchElementException`, forcing `clearCache` + JNI load + full-APK rescan every single
  time!
- **Fix**: use `getMethodsOrEmpty(key) { ... }.singleOrNull()` or `getMethodsDirectOrEmpty(key) { ... }`
  so an absent match persists an explicit empty list (ensure your `Cache.putStringList`/`getStringList`
  codec distinguishes an encoded empty list like `"v1:"` from a missing `null` key!).
- **Consolidating multiple domains on one APK with fault isolation**:
  When one APK serves 2–6 independent feature domains (e.g., `com.milink.service:ui` Fusion +
  MacCard, `com.xiaomi.mirror` Desktop + Fusion + RemoteControl, `com.xiaomi.subscreencenter`
  6 domains), open **ONE** `DexKitBridge` under a unified schema and isolate each domain with a
  dedicated `<domain>:present` list key:
  ```kotlin
  // Pass.CACHE_ONLY:
  val domain = if (getMethodsDirectOrEmpty("domain:present").isNotEmpty()) {
      readDomainInBridge(this, Pass.CACHE_ONLY, keyPrefix = "domain:")
  } else null

  // Pass.QUERY:
  val domain = runCatching {
      queryDomainInBridge(this, Pass.QUERY, keyPrefix = "domain:")
  }.getOrNull()
  getMethodsDirectOrEmpty("domain:present") {
      if (domain != null) listOf(requireNotNull(getMethodData(domain.anchor))) else emptyList()
  }
  ```
  - Cold miss on a missing key throws `NoSuchElementException` cleanly into `Pass.QUERY`.
  - If an optional domain drifts on a new OEM build, its `:present` key caches `emptyList()`,
    siblings still cache & succeed on the single bridge, and subsequent boots neither break
    siblings nor trigger fallback IPC storms (hosts check `unifiedBundle != null && subBundle == null`
    instead of re-calling legacy per-domain IPCs).

### 3.3 Defending Against Silent OEM APK Updates Without Cold-Boot SHA-256 Stalls
- **Never key solely on `versionCode`**: OEMs can replace system/plugin APK bytes while preserving
  `versionCode` (and sometimes `Build.FINGERPRINT`).
- **Two-tier identity check**:
  - *In-host lightweight cache*: fast-path check `canonicalPath + apkLength + apkLastModified`; on
    mismatch compute a ZIP central-directory stamp of `AndroidManifest.xml` + every
    `classes*.dex` (`name:size:crc`, fast with zero full-DEX decompression).
  - *`:resolver` multi-split fingerprint store*:
    1. Reuse the caller's already-loaded `PackageInfo` (avoid duplicate `PackageManager` Binder
       round-trips) and keep a short in-process TTL memo (e.g., 3 s, invalidated on `save`/`clear`)
       so back-to-back calls for the same package don't re-stat every split APK.
    2. Compute `metadataDigest` (paths, lengths, mtimes, `lastUpdateTime`, `Build.FINGERPRINT`)
       with zero heap-temp `ByteBuffer` / `String.format` churn (manual big-endian `updateLong` +
       hex char array + 128 KB `contentDigest` buffer).
    3. **Skip `save()` on unchanged `REUSED` hits** (avoid needless `SharedPreferences.commit()`
       XML fsyncs on every warm resolution).
    4. Keep `FIRST_BASELINE`, `TARGET_VERSION_CHANGED`, and `APK_METADATA_CHANGED` synchronous,
       but when `metadataDigest` still matches and only the periodic timer (e.g., 7 days) expired,
       **defer `PERIODIC_VERIFICATION` to a single-flight background thread**
       (`THREAD_PRIORITY_BACKGROUND`, `Set<String>` in-flight guard) so 7-day expiry never blocks
       9 packages synchronously during boot.
- **Zero-IPC API 102 hot-reload handoff**:
  Pass the last resolved descriptor `Bundle` (tagged with `KEY_HOST_VERSION_CODE` and schema
  version) in `onHotReloading()`'s `savedInstanceState`. In `onHotReloaded()`, validate
  `savedVersion == currentHostVersionCode` and schema before consuming — eliminating `:resolver`
  IPC entirely across hot reloads.
- **Atomic file writes**: write to `<name>.<uuid>.tmp` → `stream.fd.sync()` → `renameTo(target)`;
  bound max bytes read from cache files; cache write failures must never discard an already
  verified in-memory resolution.

---

## 4. Reflection Safety & High-Precision Query Design

### 4.1 Pure-Java Descriptor Reflection (`HostDescriptorReflector`)
Never call `DexMethod.getMethodInstance(loader)`, `DexField.getFieldInstance(loader)`, or
`DexConstructor.getConstructorInstance(loader)` in hooked processes:
- `InstanceUtil` falls back to `NativeReflect` (crashing with `UnsatisfiedLinkError` when
  `libdexkit.so` is isolated to `:resolver`), pins `ClassLoader`s in `AdaptiveLoaderCache`, and
  calls `Class.forName(name, true, loader)` (running `<clinit>` on background threads).
- Instead, use `DexMethod` / `DexField` **only as descriptor parsers** and resolve purely in Java:

```kotlin
internal fun DexMethod.resolveHostMethod(classLoader: ClassLoader): Method {
    check(isMethod) { "Expected method descriptor, got: $this" }
    val owner = loadHostType(className, classLoader)
    val params = paramTypeNames.map { loadHostType(it, classLoader) }.toTypedArray()
    val expectedReturn = loadHostType(returnTypeName, classLoader)
    var current: Class<*>? = owner
    while (current != null) {
        val exact = current.declaredMethods.firstOrNull { m ->
            m.name == name &&
                m.returnType == expectedReturn &&
                m.parameterTypes.contentEquals(params)
        }
        if (exact != null) return exact.apply { isAccessible = true }
        current = current.superclass
    }
    throw NoSuchMethodException(toString())
}

private fun loadHostType(typeName: String, loader: ClassLoader): Class<*> = when (typeName) {
    "boolean" -> java.lang.Boolean.TYPE
    "byte" -> java.lang.Byte.TYPE
    "char" -> java.lang.Character.TYPE
    "short" -> java.lang.Short.TYPE
    "int" -> java.lang.Integer.TYPE
    "long" -> java.lang.Long.TYPE
    "float" -> java.lang.Float.TYPE
    "double" -> java.lang.Double.TYPE
    "void" -> Void.TYPE
    else -> Class.forName(
        if (typeName.endsWith("[]")) DexSignUtil.getTypeSign(typeName).replace('/', '.') else typeName,
        false,
        loader,
    )
}
```

Key properties:
- `initialize = false` prevents premature `<clinit>` on sensitive OEM/SystemUI classes.
- Matching `m.returnType == expectedReturn` disambiguates JVM covariant bridge methods with
  identical name & parameter types.
- Walking `current = current.superclass` matches inherited members when DexKit emits a subclass
  descriptor.
- When OEM symbols are stable and un-obfuscated (e.g., fixed SystemUI class/method names or non-obfuscated utility gates), try direct reflection **first** (`BYPASSED`, `queries=0`, `bridges=0`, `jniLoads=0`) and call `:resolver` **only** when a specific obfuscated/anonymous class (such as `VirtualPasteEvent$*`) actually drifts. During API 102 `onHotReloaded()`, explicitly preserve `BYPASSED` cache state in `HookHealth` / `handoffBundle` instead of downgrading it to `STALE`/`UNRESOLVED` merely because no `:resolver` descriptor bundle was carried.

### 4.2 Role-Proof, Tiered & Hintless Matchers
- **Tiered anchors & strict structural fallback when upstream removes a flag/string**:
  - Tier 1: exact ASCII string-pool anchor (`usingEqStrings(...)` with `findFirst = false`) —
    fastest $O(\log |S|)$ binary search + 0-task DEX skip;
  - Tier 2: source-trace / log / Compose anchor (`usingStrings(...)`);
  - Tier 3: pure structural graph fallback (callers/callees, field Read/Write, parameter/return
    types, enum-constant proofs). Keep the primary anchor strict (`markers.size == 1`) and enter
    the hintless structural graph fallback **only** when `markers.isEmpty()` (e.g., upstream
    deleted an old feature flag or diagnostic string): walk from a known surviving method/owner
    via instance field types, exact invoke/field-use counts, and caller ownership, still enforcing
    `matches.size == 1` and logging per-stage candidate counts (`coordinators / gates / models /
    targets`) so misses and ambiguities remain diagnosable.
- **Optional secondary hooks across host versions**: when a newer host version removes a secondary
  target (such as a constructor flag initializer that became unnecessary), represent that resolved
  slot as nullable and gate API 102 hot-reload re-resolution (`needsResolution`) on
  `slot != null && id !in oldHookIds` so reloads never rescan DexKit searching for a deleted hook.
- **Deoptimize small gates/constructors together with callers**: for small 0-arg `boolean` gates
  or constructors prone to ART JIT inlining, use DexKit `target.getCallers()` to `deoptimize` both
  the hooked executable and every caller (methods and constructors), checking every boolean return
  value and logging `deoptimized=succeeded/attempted` at `INFO` on full success and `WARN` on
  partial failure.
- **Fail closed with budgets**: cap candidate count (`check(candidates.size <= 64)`) and require
  strict uniqueness (`check(matches.size == 1)`). Distinguish `MISS` vs `UNIQUE` vs `AMBIGUOUS`
  in diagnostics; never blindly take `.first()`.
- **Match runtime binder/hook constraints & preserve safety-critical sibling gates**: ensure every constraint assumed at hook/call time (exact parameter types, static vs instance, non-abstract, non-synthetic `modifiers and 0x1000 == 0`, bounded transitive dependency walk) is checked inside the matcher rather than failing later at runtime. When adding unlock domains into an existing single-bridge APK bundle, bump `SCHEMA_VERSION`, structurally disambiguate non-privileged/non-car methods from safety-critical sibling checks (such as driving-safety `AndroidPadCar` gates), and pair with explicit core-system package hard-protection lists rather than hooking a broad shared helper.
- **Kotlin / R8 obfuscation quirks**: OEMs frequently obfuscate `kotlin.jvm.internal.Intrinsics`
  simple names; match its namespace + descriptor regex
  (`Lkotlin/jvm/internal/[^;]+;->[^;(]+\(Ljava/lang/Object;Ljava/lang/String;\)V`) instead of
  hardcoding `Intrinsics.checkNotNullParameter`.
- **Full R8 class-name obfuscation (e.g., Fold OEM builds) & eager `HostContract` validation**:
  - When a form-factor APK enables full R8 class renaming (obfuscating internal classes as well as
    `androidx.lifecycle.MutableLiveData` / `Observer`), replace hardcoded internal class literals
    with DexKit `2.3.1` `searchPackages(...)` + exact-package checks, pure-metadata parameter-type
    queries (`paramTypes(..., null, ...)` — avoids full-APK `kMethodUsingString` warmup and cuts
    cold scan time ~3×), and direct `.invokes` call-graph propagation from uniquely anchored
    entrypoints.
  - Validate the entire **`HostContract`** (all reflected host classes' `classLoader === expectedLoader`,
    package-private constructors via `getDeclaredConstructor(...).apply { isAccessible = true }`,
    and single-abstract-method callback dispatch by exact `Method` identity) **inside both cache
    `restore()` and before persisting fresh scan results**. Validating only `reflect()` on restore
    allows a host-loaded but contract-incompatible cache entry to skip rediscovery and strand the
    host permanently in a diagnostic fallback.
  - Exercise obfuscated host contracts in pure JVM tests via a separate-package Java fixture so
    package-private constructors/classes are genuinely tested against `isAccessible = true` and
    `IllegalAccessException`.
- **Negative caching & `SoftReference` for optional host utilities**: when an older OEM build omits
  an optional utility class completely (e.g., pre-AI-HD-Icon `ThemesFold 80.8.4.0`), cache both
  positive hits (`SoftReference` inside `WeakHashMap<ClassLoader, Resolution>`, preventing minor-GC
  thrashing while staying reclaimable) and explicit negative misses (`null`), narrow catch blocks
  to `ClassNotFoundException` / `LinkageError` / `SecurityException`, and fail closed if a required
  guard method (such as `isFeatureSupported(Context)`) is missing or ambiguous.
- **Thread budgeting & coalescing**: call `dex.setThreadNum(1)` inside system processes (`2` max
  for huge app APKs or `:resolver` background scans) and coalesce repeated lifecycle triggers onto
  one pending slot so concurrent `DexKitBridge` scans never race inside the same process.

---

## 5. Offline Desktop Testing & LGPL 3.0 Compliance

### 5.1 Offline Verification Against Pulled OEM APKs
- Pull the exact target APK set (`pm path <pkg>`) and record SHA-256 hashes before writing queries.
- DexKit can execute offline on macOS/Linux JVM against pulled APKs using desktop `libdexkit.dylib`
  / `libdexkit.so` alongside `dexkit.jar`, validating `UNIQUE` / `MISS` / `AMBIGUOUS` outcomes and
  `getDexNum()` across multiple OEM builds before deploying to a device.
- Pair offline matcher verification with automated cache-only unit/instrumented tests asserting
  every required role restores with zero `DexKitBridge` creation and zero JNI loads.

### 5.2 LGPL 3.0 + Apache 2.0 Distribution Checklist
Because DexKit's native `Core/` is licensed under **LGPL 3.0** (and Kotlin/Java wrapper under
**Apache 2.0**), any APK distributing `org.luckypray:dexkit` should include:
1. Bundled license texts: `DexKit-Apache-2.0.txt`, `DexKit-LGPL-3.0.txt`, and `GPL-3.0.txt`.
2. Prominent attribution notice (e.g., `META-INF/DEXKIT-NOTICE` and in-app Third-Party Notices).
3. Corresponding DexKit release source link (`https://github.com/LuckyPray/DexKit/tree/<version>`)
   and step-by-step instructions (`DexKit-SOURCE.txt`) for rebuilding/relinking the app against a
   user-modified DexKit AAR, explicitly preserving the recipient's right to modify DexKit and
   reverse-engineer the app to debug those modifications.

---

## 6. External Community Reference Notes (Non-Authoritative)

> **Provenance notice**: The items below are summarized from external open-source skill
> documentation and are **not** primary firsthand measurements from this repository. Verify
> benchmark numbers and API specifics against the resolved DexKit JAR and your target APK before
> relying on them.

- **Source**: [sakura520222/skill](https://github.com/sakura520222/skill) →
  `skills/lsposed-module-dev/references/reflection-dexkit.md` (v1.0.0, snapshot `2026-12-03`, citing
  `LuckyPray/DexKit@57701b7f` / `2.3.1`):
  - **Chained `findClass` → `findMethod` performance** *(benchmark from upstream DexKit docs,
    unmeasured locally)*: prefer `bridge.findClass { ... }.findMethod { ... }` over
    `bridge.findMethod { matcher { declaredClass { ... } } }`, which re-evaluates the class matcher
    for every method in DEX (upstream example cites `4310ms` → `77ms`). Note: per first-hand C++
    verification in [engine-internals-and-optimization.md](./engine-internals-and-optimization.md),
    if the class name is already known as an exact string, `declaredClass = "pkg.Cls"` or
    `bridge.getClassData("pkg.Cls")?.methods` is even faster because `ClassData.findMethod` only
    sets `in_classes` and still schedules across every DEX.
  - **Batch string queries**: merge multiple independent string-anchor lookups with
    `batchFindClassUsingStrings` / `batchFindMethodUsingStrings` to scan once — **without**
    setting `searchPackages`/`excludePackages`/`inClasses` (which disables `inverted_strings`).
  - **`modifiers` vs `accessFlags`**: `modifiers` mirrors `java.lang.reflect.Modifier`, while
    `accessFlags` exposes raw DEX `DexAccessFlags` (such as `CONSTRUCTOR` and
    `DECLARED_SYNCHRONIZED`).
  - **Descriptor syntax**: Dalvik descriptors name constructors `<init>` and static initializers
    `<clinit>`, while query fields like `className` / `returnType` use Java notation (`int`,
    `java.lang.String`, `int[]`).
