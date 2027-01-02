---
name: dexkit-android-xposed
description: >-
  Design, implement, optimize, cache, debug, and audit LuckyPray DexKit (`org.luckypray:dexkit`)
  in Android and libxposed API 102 Xposed modules. Use whenever adding or upgrading DexKit,
  resolving obfuscated host/OEM APK classes, methods, or fields, designing `:resolver` process
  isolation or `DexKitCacheBridge` + MMKV caches, fixing FlatBuffers `FLATBUFFERS_23_5_26`
  `NoSuchMethodError`, `RecyclableBridge` / ClassLoader hot-reload leaks, `libdexkit.so`
  `UnsatisfiedLinkError` across reloads, native thread-pool `SIGABRT`, C++ query engine
  performance (`usingEqStrings`, `findFirst`, `declaredClass`, `COMP_DEFLATE`, single-bridge
  consolidation), pure-Java descriptor reflection, offline desktop `libdexkit.dylib`/`.so`
  verification, or LGPL 3.0 compliance notices.
---

# DexKit Android & libxposed API 102 Engineering Guide

Practical contract for using `org.luckypray:dexkit` (verified baseline `2.3.1`, native Core
`f86a036`) safely and fast in production Android Xposed modules under `libxposed` API 102
(`autoHotReload=true`).

---

## Core Iron Rules

1. **Never force-upgrade DexKit's transitive `flatbuffers-java` runtime.**
   DexKit `2.3.x` generated classes call `com.google.flatbuffers.Constants.FLATBUFFERS_23_5_26()`.
   Forcing `com.google.flatbuffers:flatbuffers-java` to `25.x` removes that symbol and crashes at
   runtime with `NoSuchMethodError`. Keep FlatBuffers pinned to DexKit's companion `23.5.26`.
2. **Never put `libdexkit.so` in `META-INF/xposed/native_init.list`.**
   `libdexkit.so` is a plain JNI analysis library and exports no `native_init` symbol. Also never
   blindly copy `packaging.resources.excludes += "**"` from minimal samples (it strips Kotlin and
   DexKit metadata).
3. **Never confuse `RecyclableBridge.close()` with `destroy()`, never host `MMKV` + `DexKitCacheBridge` inside API 102 hooked processes, and never open a `SINGLE_PROCESS_MODE` MMKV store from two processes.**
   - `RecyclableBridge.close()` only returns the wrapper to a weak pool; always call
     `bridge.destroy()` in `finally` on both cache-only and query passes.
   - `MMKV` retains a permanent JNI global class reference to `com.tencent.mmkv.MMKV` with no
     `JNI_OnUnload`. Running `MMKV + DexKitCacheBridge` directly in hooked hosts pins old module
     `ClassLoader`s across reloads until LSPosed hits its 8-generation limit. Isolate them in an
     unhooked `:resolver` `ContentProvider` process outside `scope.list` and pass only
     classloader-neutral descriptor strings across Binder.
   - Never invoke a `:resolver` scanner directly from the main UI process when `:resolver` opens
     `MMKV` in `SINGLE_PROCESS_MODE` — the main UI process will silently corrupt MMKV state and
     map `libdexkit.so` into the UI process.
4. **Enforce zero-JNI cache hits (`Pass.CACHE_ONLY` before `Pass.QUERY`) and zero-IPC hot reloads.**
   - Do **not** call `System.loadLibrary("dexkit")` until a cache-only lookup misses or fails
     integrity checks. A warm hit on an unchanged host APK must prove
     `queries=0, bridges=0, jniLoads=0`.
   - On API 102 hot reload, carry validated descriptor `handoffBundle`s (gated on
     `hostVersionCode` + schema version) via `savedInstanceState` so active hosts restore hooks
     with **0 `:resolver` IPCs** and **0 MMKV reads**.
   - Never use `getMethodOrNull` / `getClassOrNull` / `getFieldOrNull` for optional keys under
     default `CacheFailurePolicy.NONE` (misses are **not** persisted and trigger a full-APK rescan
     on every boot). Use `getMethodsOrEmpty` / `getMethodsDirectOrEmpty` so absent results persist
     an explicit empty list.
5. **Never call `DexMethod.getMethodInstance(loader)` / `DexField.getFieldInstance(loader)` / `DexConstructor.getConstructorInstance(loader)` inside hooked hosts.**
   DexKit's `InstanceUtil` falls back to `NativeReflect` (requiring `libdexkit.so` JNI), retains
   `ClassLoader` entries in `AdaptiveLoaderCache`, and triggers `Class.forName(name, true, loader)`
   (`<clinit>`). Use `DexMethod`/`DexField` strictly as descriptor parsers and reflect via a
   pure-Java `HostDescriptorReflector` using `Class.forName(name, false, loader)` +
   `getDeclaredMethod`/`getDeclaredConstructor`/`getDeclaredField` (walking superclasses and
   disambiguating bridge methods by exact return type).
6. **Handle multi-ClassLoader `libdexkit.so` reload conflicts whenever DexKit runs inside a hooked host.**
   If a module intentionally runs `DexKitBridge` inside a hooked process (no `:resolver` provider),
   API 102 hot reload will throw `UnsatisfiedLinkError` (`already loaded in another ClassLoader` /
   `no implementation found`) when the new generation calls `System.loadLibrary("dexkit")`. Fall
   back to copying `libdexkit.so` from `BaseDexClassLoader.findLibrary("dexkit")` into host
   `codeCacheDir` (never `cacheDir`), calling `check(copy.setReadOnly())` (Android 14+ DCL rule),
   calling `System.load(...)`, and deleting the temp file in `finally`. Check `bridge.isValid`
   immediately after `DexKitBridge.create(...)`.
7. **Consolidate multi-domain scans onto ONE `DexKitBridge` per target APK, cap concurrency, and respect C++ engine hot paths.**
   - Every `DexKitBridge.create(apkPath)` on a `COMP_DEFLATE` APK allocates anonymous `mmap` equal
     to all uncompressed DEX bytes and unzips using `hardware_concurrency()` threads before
     `setThreadNum()` can run. Open **at most 1 bridge per target APK** on cold miss (using
     per-domain `<domain>:present` markers for fault isolation), serialize cross-package cold scans
     globally (`Semaphore(1, true)`), and call `setThreadNum(1..2)`.
   - Follow verified C++ query fast paths: keep `findFirst = false` when using exact ASCII
     `usingEqStrings(...)` (enables $O(\log |S|)$ `Route::Range` binary search + 0-task DEX skip),
     use exact `declaredClass = "pkg.Cls"` or `getClassData(owner)?.methods` (avoiding
     `ClassData.findMethod` cross-DEX scans), never attach `searchPackages`/`inClasses` to
     `batchFind*UsingStrings` (disables `inverted_strings`), and avoid `invokeMethods`/`.invokes`
     or `field.readers` when same-class metadata suffices. See
     [references/engine-internals-and-optimization.md](./references/engine-internals-and-optimization.md).
8. **Never trust `versionCode` alone, never block boot on periodic SHA-256, and never grab `.first()` on ambiguous matches.**
   Bind cache identity to `packageName + versionCode + matcherSchema` **plus** APK content/metadata
   identity (ZIP DEX/Manifest CRC stamp or base+split SHA-256). Keep `FIRST_BASELINE`,
   `TARGET_VERSION_CHANGED`, and `APK_METADATA_CHANGED` synchronous, but run expired
   `PERIODIC_VERIFICATION` asynchronously single-flight when `metadataDigest` still matches so
   7-day expiry never stalls a cold boot. Enforce candidate budgets (`<= 64`) and strict uniqueness
   (`matches.size == 1`); fail closed on `MISS` (`0`) or `AMBIGUOUS` (`> 1`).
9. **Use DexKit only to locate runtime symbols already proven by static reverse engineering, and ship LGPL 3.0 + Apache 2.0 compliance notices.**
   Prove control flow offline first (e.g., via DexSQL / JADX). DexKit's Kotlin/Java layer is
   Apache 2.0 while native C++ `Core/` is **LGPL 3.0** — ship both license texts, GPL 3.0,
   attribution, and rebuild/relink instructions.

---

## Quick Triage Decision Table

| Symptom | Likely Root Cause | First Check & Fix |
| --- | --- | --- |
| `NoSuchMethodError: Constants.FLATBUFFERS_23_5_26` | Transitive `flatbuffers-java` upgraded past `23.5.26` | Check `./gradlew :app:dependencyInsight --dependency flatbuffers-java`; keep pinned to `23.5.26`. |
| `UnsatisfiedLinkError: already loaded in another ClassLoader` / `No implementation found` after hot reload | New API 102 generation calling `System.loadLibrary("dexkit")` in a hooked host | Prefer `:resolver` process; if in-host, copy from `BaseDexClassLoader.findLibrary("dexkit")` to `codeCacheDir`, `setReadOnly()`, `System.load`, delete in `finally`. |
| Warm boot still triggers full APK scan (`REBUILT` / `queries > 0`) on every launch | Optional key called via `getMethodOrNull`/`getFieldOrNull` under `CacheFailurePolicy.NONE` | Switch optional keys to `getMethodsOrEmpty` / `getMethodsDirectOrEmpty` so empty results persist cleanly in MMKV (verify codec distinguishes empty list from missing key). |
| `:resolver` RSS spikes by 100+ MB and stalls boot after OTA | Multiple domains opening separate bridges on the same `DEFLATED` APK, or concurrent cross-package cold scans | Merge domains on the same APK into 1 bridge with `<domain>:present` markers; serialize `Pass.QUERY` with `Semaphore(1, true)` + `setThreadNum(2)`. |
| Every 7 days cold boot lags by 2–5 s despite warm MMKV cache | Synchronous periodic SHA-256 across all target APKs (and large splits) on the critical resolution path | When `metadataDigest` matches, defer expired `PERIODIC_VERIFICATION` to a single-flight background thread; pass preloaded `PackageInfo` and skip `save()` on unchanged `REUSED` hits. |
| Cold query takes seconds despite exact string anchor | `findFirst = true` (disables `PlanRootStringCandidates` binary search), default `Contains` (KMP `std::vector` per check), `declaredClass { ... }` per method, or `batchFind*` + `searchPackages` (disables `inverted_strings`) | Use `findFirst = false` + exact ASCII `usingEqStrings`, `getClassData(owner)?.methods`, exact `declaredClass = "pkg.Cls"`, or separate `findClass` -> `findMethod`. See [engine-internals-and-optimization.md](./references/engine-internals-and-optimization.md). |
| Old `LspModuleClassLoader` stuck across hot reloads (`pending` grows) | `MMKV` JNI global ref, `RecyclableBridge.close()` instead of `destroy()`, or `InstanceUtil` `AdaptiveLoaderCache` inside hooked host | Move `MMKV + DexKitCacheBridge` to `:resolver`; call `bridge.destroy()` in `finally`; replace `getMethodInstance`/`getFieldInstance` with pure-Java `HostDescriptorReflector`. |
| Unexpected `<clinit>` or `UnsatisfiedLinkError: NativeReflect` on worker thread | Calling `DexMethod.getMethodInstance(loader)` in a hooked host where `libdexkit.so` is not loaded | Replace with pure-Java `Class.forName(name, false, loader)` + `getDeclaredMethod` + exact descriptor/return-type verification. |
| Native `SIGABRT` on teardown / shared thread-pool destroy | Pre-`2.3.0` shared query scheduler destruction race | Upgrade to DexKit `2.3.1+`, destroy bridges deterministically in `finally`, serialize overlapping bridges. |
| Fixed scanner still reports degraded (`22/24`) after hot reload, or R8 update breaks `paramTypes` / `Continuation` matcher | Stale `savedInstanceState` `handoffBundle` reused without bundle schema check, poisoned `<domain>:present` empty cache, R8 parameter-order flip `(A, B) → (B, A)`, or obfuscated `kotlin.coroutines.Continuation` | Gate `handoffBundle` on **both** `hostVersionCode` and explicit bundle schema; bump domain + outer `*-bundle-vN` + handoff schemas together and log `queryWithPresence` failures; use `paramCount` + `paramTypeNames.toSet()` for independent params and avoid literal `"kotlin.coroutines.Continuation"` in obfuscated suspend matchers. |
| Main UI process maps `libdexkit.so` or corrupts `:resolver` MMKV | Main process called a scanner directly against a `SINGLE_PROCESS_MODE` MMKV store | Route all scans strictly through `:resolver` `ContentProvider`; never call scanner `resolve()` from the main UI process. |

---

## Standard Implementation Workflow

1. **Prove control flow statically first (DexSQL / JADX)**: inspect exact target base + split
   APKs to lock each role's semantic contract (owner, descriptor, callers/callees, field R/W,
   exact vs substring string anchors). Prefer stable direct reflection when OEM symbols are not
   obfuscated, falling back to `:resolver` only on miss.
2. **Choose deployment boundary**:
   - Multi-scope module or MMKV-backed `DexKitCacheBridge` → dedicated unhooked `:resolver`
     `ContentProvider` process returning classloader-neutral `Bundle` descriptors.
   - Single-host lightweight scanner without MMKV → in-host `DexKitBridge` with single-owner JNI
     loader, `codeCacheDir` read-only reload fallback, atomic JSON/text descriptor cache, and
     bounded `setThreadNum(1)`.
3. **Design one bridge per APK & cache-first transactions**:
   - Consolidate all domains targeting the same APK into one `DexKitResolverCache.resolve` call
     with per-domain `runCatching` + `<domain>:present` markers (`getMethodsDirectOrEmpty`).
   - Serialize per target package with `ReentrantLock` and serialize cross-package native `Pass.QUERY`
     with a global `Semaphore(1, true)` + `setThreadNum(1..2)`.
   - Run Pass 1 (`CACHE_ONLY`) with zero JNI load; only on miss/corruption clear the single schema
     namespace (`DexKitCacheBridge.clearCache(appTag)`), lazy-load `libdexkit.so`, run Pass 2
     (`QUERY`), and `destroy()`/`close()` in `finally`.
4. **Write C++-friendly strict role-proof matchers & pure-Java host reflection**:
   - Use exact `usingEqStrings` (`findFirst = false`), `getClassData(owner)?.methods`, memoized
     anchor lookups, and hintless structural fallbacks only when primary markers are empty. For
     obfuscated methods where R8 can reorder independent parameters or rename
     `kotlin.coroutines.Continuation`, prefer `paramCount` + `paramTypeNames.toSet()` (or companion
     domain-type + string/call anchors) over order-sensitive `paramTypes(...)` or literal
     `"kotlin.coroutines.Continuation"`, and always log domain failures inside `queryWithPresence`.
   - Reflect descriptors in hosts via pure-Java `Class.forName(name, false, loader)` (never
     `InstanceUtil` / `getMethodInstance`), and pass validated `handoffBundle` (gated on both
     `hostVersionCode` and explicit bundle schema version) across API 102 hot reload for 0-IPC
     recovery.
5. **Verify on three layers**:
   - **Offline / JVM**: run queries offline against pulled OEM APKs (`libdexkit.dylib`/`.so` +
     `dexkit.jar`) and unit-test cache schema isolation, negative-cache empty lists, pure-Java
     reflection (without triggering `<clinit>`), and caller allowlists.
   - **Cache-only & process-boundary invariants**: assert warm hits execute with
     `queries=0, bridges=0, jniLoads=0`, main UI process never maps `libdexkit.so`/MMKV, and hot
     reload uses 0 `:resolver` IPCs when host `versionCode` is unchanged.
   - **Release R8 + 2-round API 102 hot reload**: confirm minified Release preserves DexKit consumer
     rules, does not leak old `ClassLoader`s, and passes 2 consecutive in-place updates on device.

## When to Migrate Off Bundled DexKit (`libxposed` API 103 `openDex`)

When targeting **LSPosed `8013+` / `libxposed` API 103** (`io.github.libxposed:api:103.0.0-20270102.103348-5+`),
modules can replace bundled `org.luckypray:dexkit` (plus transitive `flatbuffers-java`,
`dev.rikka.ndk.thirdparty:cxx`, `libdexkit.so`, and LGPL-3.0/GPL-3.0 notice obligations) with
framework-provided `XposedInterface.openDex()` / `DexDatabase` SQL queries. Keep this skill for
API 102-only targets or historical audits, and consult
`libxposed-api102-hotreload/references/api103-opendex-migration.md` for the verified API 103
migration contract (LSPosed 8013 `min=102/target=103` probing, `SinceApiDetector` isolation,
`AppComponentFactory` wrapper `ClassLoader` parent unwrapping, `CancellationSignal` retirement,
and multi-DEX SQL invariants).

## References

- **[references/pitfalls-and-patterns.md](./references/pitfalls-and-patterns.md)**: Production
  code patterns (`:resolver` isolation, in-host reload loader, two-pass cache, multi-domain
  presence markers, pure-Java `HostDescriptorReflector`, tiered & hintless structural fallbacks,
  caller deoptimization, offline testing, LGPL 3.0 checklist).
- **[references/engine-internals-and-optimization.md](./references/engine-internals-and-optimization.md)**:
  First-hand C++ & Kotlin internals of DexKit `2.3.1` (`PlanRootStringCandidates`, `Route::Range`,
  `fast_search_dex`, `EnterQueryExecution`, `kCallerMethod`, `inverted_strings`, `COMP_DEFLATE`
  vs `COMP_STORE`, `-Oz`) and DexSQL `0.1.1` architectural lessons.
