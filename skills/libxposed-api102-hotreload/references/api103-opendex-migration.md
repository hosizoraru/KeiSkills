# libxposed API 103 (`openDex` / DexSQL) Migration & Hot-Reload Contract

Verified against `io.github.libxposed:api:103.0.0-20270102.103348-5` ([`libxposed/api#68`](https://github.com/libxposed/api/issues/68)), `io.github.libxposed:service:102.0.0`, and **LSPosed `v2.2.3-log (8013)`** across `system_server`, `SystemUI` (host + plugin), `ThemeManager`, `SecurityCenter`, `IntentResolver`, and 252 MB multi-DEX commercial apps (`tv.danmaku.bili`).

---

## 1. Gradle Coordinates & LSPosed 8013 Compatibility

- **Pin a timestamped snapshot, never a floating `-SNAPSHOT`**:
  - In `settings.gradle.kts`, scope Central Portal Snapshots strictly to `io.github.libxposed:api`:
    ```kotlin
    maven("https://central.sonatype.com/repository/maven-snapshots/") {
      mavenContent { snapshotsOnly() }
      content { includeModule("io.github.libxposed", "api") }
    }
    ```
  - Keep `io.github.libxposed:service` on stable `102.0.0` (only `api` carries `openDex` / `DexDatabase`).
- **`META-INF/xposed/module.prop` stays `minApiVersion=102`, `targetApiVersion=103` during `8013` testing (Hard Public Release Gate)**:
  - LSPosed 8013 implements API 103 SNAPSHOT #5 `openDex` while still reporting API 102 in its framework API identifier.
  - **Never gate `openDex()` on `apiVersion >= 103`**, and **never probe via reflection on `io.github.libxposed.api.*`** (`XposedInterface::class.java.getMethod("openDex", ...)` is intentionally blocked by frameworks enforcing `PROP_RT_API_PROTECTION`). Probe `xposed.openDex(...)` directly inside an isolated module executor and translate `LinkageError` (`AbstractMethodError` / `NoSuchMethodError`) or `UnsupportedOperationException` into a typed unavailable outcome so older API 102 builds fail closed cleanly while 8013+ builds work immediately.
  - **Public zero-DexKit release gate**: Treat `minApiVersion=102 / targetApiVersion=103` strictly as a dev/preview bridge for `8013`. Do **not** ship a public release that removes bundled DexKit until upstream LSPosed reports `apiVersion >= 103` and `module.prop` raises `minApiVersion=103`.

---

## 2. Single `@SuppressLint("XposedNewApi")` & R8 Two-Class Isolation Boundary

`io.github.libxposed:lint` (`SinceApiDetector`) enforces class-level `@SinceApi(API_103)` on `DexDatabase` and `DexDatabase.Batch` at **`Severity.ERROR`**, which propagates to every file referencing those types. In addition, R8 full-mode single-target devirtualization can inline a sole `DexDatabase` adapter directly into outer caller classes, triggering ART `NoClassDefFoundError` on older API 102 frameworks before a capability gate's `try/catch (LinkageError)` executes.

- Keep all `io.github.libxposed.api.DexDatabase` imports inside **one** thin adapter/executor class (e.g. `Api103DexSqlExecutor.kt` or `HostDexSql.kt`) annotated `@SuppressLint("XposedNewApi")`.
- Keep the outer capability gate (`DexSqlCapabilityGate`) free of static references to `DexDatabase` or the executor, instantiating the **module's own** executor class via `Class.forName(EXECUTOR_CLASS, true, gateLoader)` (never reflecting on `io.github.libxposed.api.*`).
- Expose module-owned `DexSqlBackend` / `DexSqlSession` / `DexSqlBatch` / `DexSqlRows` (`AutoCloseable` / `Closeable`) interfaces so `:app:lintRelease` passes with `0 XposedNewApi` errors, JVM unit tests can mock sessions without framework stubs, and R8 cannot inline `DexDatabase` across the boundary when kept opaque:
  ```proguard
  -keep interface your.pkg.dexsql.DexSqlBackend { *; }
  -keep interface your.pkg.dexsql.DexSqlSession { *; }
  -keep interface your.pkg.dexsql.DexSqlBatch { *; }
  -keep interface your.pkg.dexsql.DexSqlRows { *; }
  -keep class your.pkg.dexsql.Api103DexSqlExecutor {
      public <init>();
      public *;
  }
  ```
- Audit the final minified Release DEX (`dexsql` / `dexdump`) to prove `Lio/github/libxposed/api/DexDatabase;` and `openDex` appear **only** inside the isolated executor class(es).

---

## 3. `openDex(ClassLoader)` Boundaries & Real-Device Pitfalls

### 3.1 Custom `AppComponentFactory` Wrapper `ClassLoader`s (Observed on `tv.danmaku.bili`)

`openDex(ClassLoader)` inspects **only** DEX files owned directly by the passed `ClassLoader` and explicitly excludes parent loaders. Commercial apps that install a delegating `AppComponentFactory` wrapper—for example:

```text
PathRootClassLoader(dynamics=[], parent=dalvik.system.PathClassLoader[DexPathList[[zip file "/data/app/.../base.apk"]]])
```

throw `IllegalArgumentException: No dex file on disk in PathRootClassLoader(...)` when passed directly to `xposed.openDex(loader)`.

**Safe parent-chain unwrapping contract (`HostDexSql.open`):**
1. Try `xposed.openDex(classLoader)` first.
2. On `IllegalArgumentException`, walk `current = current.parent` for at most `8` hops, stopping at `null`, `Any::class.java.classLoader` (`BootClassLoader`), or `ClassLoader.getSystemClassLoader()`.
3. **Guard against cross-APK parent mismatch**:
   - If `expectedPath` is supplied and matches `candidate.toString()` (or its canonical path), allow `openDex(candidate)`.
   - If `expectedPath` is an immutable system path and does **not** appear in `candidate.toString()`, skip that parent (prevents a plugin child loader such as `MIUISystemUIPlugin.apk` from accidentally scanning host `MiuiSystemUI.apk`) and fall through to `openSystemFile`.
   - If `expectedPath` is a non-system path and `candidate.toString()` contains `"DexPathList["` without `expectedPath`, skip that parent; allow empty intermediate wrappers (`"DexPathList[" !in description`) to keep walking.
4. Keep reflecting live classes/methods on the **original** `classLoader` (not the unwrapped parent) so delegation rules stay intact.

### 3.2 `BootClassLoader` Archives & Immutable `FileChannel.map`

Because `openDex(ClassLoader)` excludes `BootClassLoader`, system framework archives like `/system/framework/framework.jar` must be opened via `openDex(ClassLoader, ByteBuffer...)`.

- **Strictly gate `FileChannel.map(READ_ONLY, ...)` to immutable system partitions**: `/system/`, `/system_ext/`, `/product/`, `/apex/`, validating **both** the raw path (rejecting `..` segments) and `File(path).canonicalPath`.
- **Never memory-map mutable `/data/` APKs**: in-place updates or truncation of `/data/app/` files while mapped cause fatal `SIGBUS`. Always access `/data/` APKs through `openDex(ClassLoader)` (or parent-unwrapped `PathClassLoader`).

### 3.3 Multi-Split APKs & Binder-Thread Guard

- `openDex(ClassLoader)` automatically indexes all split APKs loaded into the host `PathClassLoader` (verified on 16-split `com.xiaomi.xmsf` including `split_auth.apk` in ~243 ms on ARM64), eliminating manual split APK path selection.
- **Never fall back to synchronous `openDex` on `onHotReloaded()` Binder threads**: if deferred worker admission fails during hot reload, fail closed or defer retry rather than running `openDex` inline on the Binder callback thread.

---

## 4. API 102/103 Hot-Reload Cancellation Safety

- **Never call uncancelable `DexDatabase.query()` in production hosts.** Route every query through `DexDatabase.newBatch()` + `Batch.execute(freshCancellationSignal)` and `use {}` so `Batch.close()` closes all queued cursors even on cancellation or exception.
- **Short-circuit empty batches**: guard `runBatch(queries)` with `if (queries.isEmpty()) return emptyList()` so dynamically empty stages never call `Batch.execute()` with zero queued queries.
- **Cancel via `CancellationSignal` and/or fast-fail active sessions — never call `DexDatabase.close()` from `onHotReloading()`.** Calling `close()` concurrently on a busy SQLite handle deadlocks or races with the worker thread. Instead:
  1. Maintain a `HostDexCancellation` registry tracking active `CancellationSignal`s with a `retiring` flag, and/or a generation-scoped active-session counter (`DexSqlSessionRegistry`, `AtomicInteger.trackActive { ... }`).
  2. Inside `onHotReloading()` (`onAdmissionClosed`), call `cancellation.cancelAll()` (sets `retiring = true`, cancels every active signal, and immediately cancels any signal created concurrently), or fast-fail (`return false`) while `activeCount() > 0` if an uninterruptible open/scan window is still active.
  3. Let the discovery worker unwind via `OperationCanceledException` (or finish its bounded scan) and close its own `DexDatabase` in `use {}` / `finally` on the owning worker thread.
  4. If retirement aborts and rolls back, call `cancellation.reset()` so subsequent queries succeed.

---

## 5. DexSQL Query, Architecture & Offline Verification Invariants

- **Multi-DEX definitions & cross-DEX joins**: Reference-only rows in `methods` have `NULL` `access_flags` and `opcode_hex`. Always filter `method_kind IS NOT NULL`, join cross-DEX calls by full descriptor (`c.callee = d.descriptor`, never `(file_id, callee_idx)`), deduplicate split APKs by smallest `file_id` (`ORDER BY file_id ASC`), and fail closed when >1 distinct descriptor matches in the winning `file_id` (never `.first()`).
- **Exact v0.2.1 / API 103 #5 schema gotchas**:
  - String reference table is `method_strings` (not `method_using_strings`); `param_descriptors` is comma-separated; use `instr(col, ?)` for case-sensitive substring matches (never `LIKE`, which folds ASCII case and treats `_` literally); `method_field_accesses.using_type` is `'get'` / `'put'`; `proto_params` index column is `ordinal`.
  - **Ordered references**: `method_calls`, `method_field_accesses`, and `method_strings` expose an `ordinal` column—always add `ORDER BY ordinal` when call/field/string order matters.
  - **`method_using_numbers` has no `ordinal` column AND untyped 32-bit `number_type` trap**: Write order-independent set / `(opcode, long_value)` checks, and query `long_value = ?` **without** `AND number_type = 'int'`. Dalvik `const` (opcode 20) and `const/high16` (opcode 21, e.g., `0x40000 = 262144`) are untyped 32-bit literals reported with `number_type = 'float'`, so filtering `number_type = 'int'` silently drops real integer constants.
  - **Synthetic D8/R8 target methods (`ACC_SYNTHETIC = 0x1000`) vs bridge methods (`ACC_BRIDGE = 0x40`)**: Blanket `(access_flags & 0x1040) = 0` drops compiler-generated synthetic methods (`access_flags = 0x1002`, e.g. `$r8$lambda`, `access$...`, Kotlin/Java helpers). Filter bridge-only `(access_flags & 64) = 0` whenever legitimate targets can be synthetic.
- **Prevent `SQLiteBlobTooBigException`**: Avoid fetching full `opcode_hex` strings for large methods across Java/JNI cursors; filter opcodes in SQL (`instr` / `substr(opcode_hex, 1, N)`) whenever inspecting bytecode patterns.
- **One `openDex` per process + per-cursor isolation (`readRowsCatching`)**: Consolidate all feature domains in a host process into a single `openDex` session and batched stages (e.g., 3–6 domains / 25–53 keys completing in 180–460 ms cold on ARM64). Wrap each cursor drain in `readRowsCatching` (rethrowing `VirtualMachineError` / `InterruptedException`) so an optional OEM feature drift never aborts core hooks or forces a second `openDex`.
- **Zero-dependency descriptor reflection**: Replace DexKit's `DexMethod` / `DexField` parsers with a pure-Kotlin bidirectional DEX descriptor parser + `Class.forName(name, false, loader)` reflection (avoiding `<clinit>`).
- **Warm caches, zero-`:resolver` retirement & minimal early-boot exception**:
  - **Cross-reload handoff (`0 openDex`)**: Pass classloader-neutral descriptor `handoffBundle`s via API 102 `savedInstanceState`, gated on `hostVersionCode` + explicit `schema` string, so warm hot reloads perform **0 `openDex`** scans.
  - **Cold-boot persistence options**:
    1. *Zero persistent symbol cache* (preferred when all hooks install after `Application.onCreate()` on a deferred worker and ARM64 cold `openDex` takes ~20–460 ms): retire cross-process `:resolver` MMKV symbol caches completely.
    2. *Minimal early-boot writeback loop* (only for hosts needing pre-`onCreate()` hooks where cold `openDex` on the startup thread would delay launch, e.g., 4 descriptors in `com.xiaomi.mirror`): let the host report descriptors asynchronously after `onCreate` through a caller-restricted provider writeback, persist in `RemotePreferences` verified by `hostVersionCode + apkStamp + schema`, and atomically replace early hooks once full deferred init completes.
    3. *Host-private `code_cache`* (for very large APKs or `system_server` `/data/system/<module>/code_cache`): key on ZIP central-directory `AndroidManifest.xml` + `classes*.dex` `(name, size, crc)` + canonical base/split paths, proving `databases=0` on warm reloads.
- **Offline fixture matrix**: Execute the exact production Kotlin SQL queries in JVM unit tests against archived OEM APKs using the local `dexsql` CLI (`dexsql query --mode json`) so SQL syntax/schema regressions fail fast before touching a device.

---

## 6. DexSQL Bytecode Query Performance & Compose Compiler `$stable` Trap

### 6.1 Primary-Key `(file_id, method_idx)` & `VALUES` Batching (17×–196× Speedup)

Filtering bytecode virtual tables (`method_calls`, `method_field_accesses`, `method_strings`, `method_using_numbers`) by descriptor string (`WHERE method = ?1 AND file_id = ?2`) does **not** push down to the DEX method index and triggers expensive per-query scans (~20–64 ms per method on desktop, ~50–250 ms on ARM64). On multi-profile hosts such as HyperOS `SystemUI`, N+1 descriptor queries turned cold `openDex()` into a **13.75 s** stall (`5.75 s` host + `8.00 s` plugin).

- **Always retain `(file_id, method_idx)` from `methods`**: Select `descriptor, file_id, method_idx, access_flags` on every definition/target lookup (use `-1` for both `file` and `methodIdx` on unresolved external references, and assert `(file < 0 && methodIdx < 0) || (file >= 0 && methodIdx >= 0)`).
- **Use primary-key filters and batch multi-method reads via `VALUES`**:
  - Single method: `WHERE file_id = ?1 AND method_idx = ?2 ORDER BY ordinal` (~10–15× faster than `WHERE method = ?1 AND file_id = ?2`).
  - Multiple methods (`chunked(250)` → at most 500 bind args; handle size-1 tail chunks with equality; return early on empty sets to avoid `IN (VALUES )` syntax errors):
    ```sql
    SELECT file_id, method_idx, callee
    FROM method_calls
    WHERE (file_id, method_idx) IN (VALUES (?1,?2),(?3,?4))
    ORDER BY file_id, method_idx, ordinal
    ```
  - Verified on `dexsql 0.2.1` (84 methods in 24 MB `plugin.apk`): `method_calls` + `method_field_accesses` + `method_strings` dropped from **`3,132 ms`** (N+1 string queries) → **`335 ms`** (N+1 `method_idx`) → **`26 ms`** (1 batched `VALUES` round-trip, **120× faster**).
  - Verified live on Android LSPosed `8013` `DexDatabase` (`hongkong` AVD, zero disk cache, `databases=2`): full `SystemUI` cold scan dropped from **`13.75 s`** (`5.75 s` host + `8.00 s` plugin) to **`0.811 s`** (`0.501 s` host + `0.310 s` plugin, **`17.0×` faster** and **`1.85×` faster than legacy C++ DexKit's `1.50 s`**, with 0 `.so` mappings and `-18.3 MiB` lower `VmHWM`).
- **Track `bodies` and `strings` independently + commit atomically on cancellation**:
  - Inside `preloadBodies(nodes, includeStrings = false)`, compute `pendingEdges` (`!in bodies`) and `pendingStrings` (`if (includeStrings) !in strings`) independently inside the same `runBatch`, so an earlier `includeStrings = false` call never causes a later `includeStrings = true` call to skip `method_strings`.
  - Collect every cursor row into local buffers and finish `resolveTargets(...)` **before** mutating `bodies`/`strings`/`callerMap`, so mid-batch `OperationCanceledException` during hot-reload retirement + rollback never leaves truncated caches.
  - Populate `emptyList()` for defined methods that return 0 rows, and short-circuit `file < 0` external stubs to `emptyList()` (never bind negative integers to `UInt32` `file_id`/`method_idx` columns).

### 6.2 Batched `callee IN (...)` Reverse Lookups & Zero-Waste Caller Reflection

- Batch multi-target reverse caller lookups via `callee IN (?1, ?2, ...)` (`chunked(500)`) joined on primary key `(file_id, method_idx)`:
  ```sql
  SELECT c.callee, m.descriptor, m.file_id, m.method_idx, m.access_flags
  FROM (SELECT DISTINCT callee, file_id, method_idx FROM method_calls WHERE callee IN (?1,?2)) c
  JOIN methods m ON m.file_id = c.file_id AND m.method_idx = c.method_idx
  WHERE m.method_kind IS NOT NULL
  ORDER BY m.file_id, m.method_idx
  ```
- **Guard against `ambiguous column name: file_id`**: When scoping to a specific archive (e.g. `services.jar`), qualify the outer predicate as `m.file_id IN (...)` and keep the inner subquery as `file_id IN (...)`.
- **Keep external targets eligible, deduplicate callers, preserve per-target budgets**: Do not filter out `file < 0` targets (framework methods have APK callers), deduplicate callers per callee across multi-DEX files, cache zero-caller targets as `emptyList()`, and keep per-target caller-count budgets independent (never sum multiple targets against a single-target cap).
- **Never load full bodies of hook callers only needed for `deoptimize()`**: Reflect callers directly from `(descriptor, modifiers)` rather than snapshotting their `invokes`/`usingFields`.

### 6.3 Kotlin Compose Compiler `inner class` `$stable` Trap in Xposed Modules

When an Xposed module lives inside the same `:app` Gradle module as Jetpack Compose UI (with the Compose Compiler plugin enabled):

- Compose Compiler omits `public static final int $stable` on Kotlin **`inner class`es** (such as `HostDexGraph.DexCall`), yet incremental compilation of another file declaring a `data class` holding that type (e.g., `data class Proof(val method: DexCall, ...)`) emits `getstatic ...$DexCall.$stable:I` inside `<clinit>`.
- In minified Release APKs, this throws runtime `java.lang.NoSuchFieldError: No field $stable of type I` and can silently disable optional discovery profiles caught by fail-soft guards.
- **Fix**: Define graph-handle types (`DexCall`, `DexOwner`) as regular nested or top-level classes holding an explicit `internal val graph` parameter instead of `inner class`. Compose Compiler then emits `$stable` consistently across clean and incremental builds, and batch helpers can also assert `require(nodes.all { it.graph === this })` to catch cross-graph handle bugs loudly.

---

## 7. Real-Device ARM64 Performance, Memory & Benchmarking Characteristics (LSPosed 8013)

Measured head-to-head on physical ARM64 HyperOS 4 (`M610BB`, LSPosed `8013`) comparing bundled DexKit `2.3.1` (`:resolver` MMKV + `libdexkit.so`) against in-host API 103 `openDex` (`DexDatabase`) across 12 scanned OEM packages (6 MB–243 MB APKs):

- **Zero-unzip `openDex` beats DexKit on `DEFLATE` and large multi-DEX APKs**:
  - `openDex(ClassLoader)` opens in `0–19 ms` (deferring table/bytecode decoding lazily to the first query) instead of unzipping `DEFLATE` DEX payloads into anonymous `mmap` like `DexKitBridge.create(apkPath)`.
  - Even on a 243 MB / 32-DEX `DEFLATE` APK (`1.25M` methods), in-host DexSQL cold scan completed in `269 ms` vs DexKit `611 ms` (`2.27×` faster), and a second `openDex(ClassLoader)` in the same process on a 60 MB `DEFLATE` APK took only `open=0ms, query=3ms` (vs `109 ms` for a second DexKit bridge).
  - Eliminating `:resolver`'s global `Semaphore(1, true)` removes cross-package cold-boot/OTA queueing (where 200–300 ms DexKit scans previously stalled hosts for `1.2–1.5 s`).
- **Host & `:resolver` memory behavior**:
  - `DexDatabase.use {}` releases its temporary SQLite/index buffers cleanly on `close()`: scanned host processes (including `SystemUI` and 243 MB `VoiceAssist`) show ~0 permanent Native Heap growth after cold `openDex`.
  - Removing `libdexkit.so` + DexKit MMKV from `:resolver` cuts permanent `:resolver` memory dramatically (verified `-63%` Total PSS `52.0 → 19.3 MB`, `-76%` Private Dirty `34.4 → 8.1 MB`, and `-91%` Native Heap `28.3 → 2.6 MB`), because `libdexkit.so`'s C++ allocator arenas otherwise stay pinned even after `bridge.destroy()`.
- **Batch amortization vs fragmented follow-up rounds**:
  - `DexDatabase.newBatch()` amortizes wide scans strongly (e.g., 43 queries in `122 ms`, 16 queries in `28 ms`). Conversely, fragmenting Stage 2+ into many small `runBatch` / standalone `query()` round-trips can cost **2× more** than Stage 1 (`52 ms` across 8 small follow-ups vs `28 ms` for 16 Stage-1 queries). Collapse dependent lookups into the fewest `Batch` stages possible, and keep selective filters (`class_descriptor =`, rare `param_descriptors`) in the driving clause.
  - Touching a new bytecode virtual table (`method_calls`, `method_field_accesses`, `method_using_numbers`) for the first time in a session pays a lazy table-decoding step; avoid touching extra bytecode tables unless required by the matcher.
- **Real-device Android benchmarking pitfall (BIG.LITTLE & reload-storm contention)**:
  - Never compare a single cold `openDex` run measured during a multi-process hot-reload storm (or on throttled background little cores) against an isolated foreground run: concurrent reload contention inflates ARM64 `openDex` wall time by **`3×–9×`** (e.g., `66 ms` isolated → `603 ms` during a 22-process reload storm; `81 ms` → `406 ms`; `282 ms` → `864 ms`). Always measure isolated single-host cold launches alongside concurrent reload storms before blaming SQL plans.
