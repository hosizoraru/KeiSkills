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
- **`META-INF/xposed/module.prop` stays `minApiVersion=102`, `targetApiVersion=103`**:
  - LSPosed 8013 implements API 103 SNAPSHOT #5 `openDex` while still reporting API 102 in its framework API identifier.
  - **Never gate `openDex()` on `apiVersion >= 103`**. Probe `xposed.openDex(...)` directly and translate `LinkageError` (`AbstractMethodError` / `NoSuchMethodError`) into a typed `DexSqlUnavailableException` (`IllegalStateException`) so older API 102 builds fail closed cleanly while 8013+ builds work immediately.

---

## 2. Single `@SuppressLint("XposedNewApi")` Boundary

`io.github.libxposed:lint` (`SinceApiDetector`) enforces class-level `@SinceApi(API_103)` on `DexDatabase` and `DexDatabase.Batch` at **`Severity.ERROR`**, which propagates to every file referencing those types.

- Keep all `io.github.libxposed.api.DexDatabase` imports inside **one** thin adapter object (e.g. `HostDexSql.kt`) annotated `@SuppressLint("XposedNewApi")`.
- Expose module-owned `HostDexDb` / `HostDexBatch` interfaces (`Closeable`) to the rest of the codebase so `:app:lintRelease` passes with `0 XposedNewApi` errors without sprinkling suppressions.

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

---

## 4. API 102/103 Hot-Reload Cancellation Safety

- **Never call uncancelable `DexDatabase.query()` in production hosts.** Route every query through `DexDatabase.newBatch()` + `Batch.execute(freshCancellationSignal)` and `use {}` so `Batch.close()` closes all queued cursors even on cancellation or exception.
- **Cancel via `CancellationSignal`, never call `DexDatabase.close()` from `onHotReloading()`.** Calling `close()` concurrently on a busy SQLite handle deadlocks or races with the worker thread. Instead:
  1. Maintain a `HostDexCancellation` registry tracking active `CancellationSignal`s with a `retiring` flag.
  2. Inside `onHotReloading()` (`onAdmissionClosed`), call `cancellation.cancelAll()` (sets `retiring = true`, cancels every active signal, and immediately cancels any signal created concurrently).
  3. Let the discovery worker unwind via `OperationCanceledException` and close its own `HostDexDb` / `HostDexSession` in `finally`.
  4. If retirement aborts and rolls back, call `cancellation.reset()` so subsequent queries succeed.

---

## 5. DexSQL Query & Offline Verification Invariants

- **Multi-DEX definitions**: Reference-only rows in `methods` have `NULL` `access_flags` and `opcode_hex`. Always filter `method_kind IS NOT NULL` and deduplicate per descriptor by smallest `file_id`.
- **Ordered references**: `method_calls`, `method_field_accesses`, and `method_strings` expose an `ordinal` column—always add `ORDER BY ordinal` when call/field/string order matters.
- **`method_using_numbers` has no `ordinal` column**: Write order-independent set / `(opcode, long_value)` checks rather than assuming positional ordering.
- **Prevent `SQLiteBlobTooBigException`**: Avoid fetching full `opcode_hex` strings for large methods across Java/JNI cursors; filter opcodes in SQL (`instr` / `substr(opcode_hex, 1, N)`) whenever inspecting bytecode patterns.
- **Zero-dependency descriptor reflection**: Replace DexKit's `DexMethod` / `DexField` parsers with a pure-Kotlin bidirectional DEX descriptor parser + `Class.forName(name, false, loader)` reflection (avoiding `<clinit>`).
- **Warm caches**: Persist resolved descriptors in host-private `code_cache` (or `/data/system/<module>/code_cache` for `system_server`) keyed on ZIP central-directory `AndroidManifest.xml` + `classes*.dex` `(name, size, crc)` + canonical base/split paths, proving `databases=0` on warm reloads.
- **Offline fixture matrix**: Execute the exact production Kotlin SQL queries in JVM unit tests against archived OEM APKs using the local `dexsql` CLI (`dexsql query --mode json`) so SQL syntax/schema regressions fail fast before touching a device.
