# DexKit 2.3.1 Engine Internals & DexSQL Architectural Lessons

First-hand findings verified directly against `org.luckypray:dexkit:2.3.1` (`Core/` & `dexkit/`
commit `f86a036`) and `dexsql 0.1.1` (`LSPosed/dexsql-release`, `rustc 1.94.0`).

---

## 1. DexKit 2.3.1 C++ Query Engine Hot Paths & Traps

### 1.1 `findFirst = true` Disables String Binary Search (`dex_item_find.cpp:76,118`)
- `PlanRootStringCandidates` runs **only when `!find_first`**.
- Setting `findFirst = true` forces `Route::Legacy` (full DEX scan + Aho-Corasick trie
  construction) instead of `Route::Range` binary search over sorted `string_ids`.
- **Rule**: Keep `findFirst = false` on string-anchored queries unless you explicitly want an
  early-exit non-string structural scan.

### 1.2 `usingStrings(...)` Defaults to `Contains` → Heap-Allocated KMP (`string_match.h:90-93`)
- Default `usingStrings(...)` uses `StringMatchType.Contains`, which:
  1. Disqualifies `PlanRootStringCandidates` `Route::Range` binary search, and
  2. Calls `kmp::FindIndex(...)` per string match, heap-allocating `std::vector<int>` on every
     invocation.
- **Fast path**: Non-empty ASCII **`Equals` (`usingEqStrings(...)`)** or **`StartsWith`** with
  `ignoreCase = false` and `findFirst = false` activates:
  - $O(\log |S|)$ binary search on sorted DEX `string_ids` (`Route::Range`),
  - `Route::Empty` **0-task DEX skipping** when a DEX lacks the anchor string completely, and
  - `proves_all_strings` skipping redundant per-method string re-checks.
- **Caveat**: Only switch a `usingStrings(...)` anchor to `usingEqStrings(...)` after verifying
  against the exact target APK (e.g., via DexSQL) that the DEX string literal has no log prefix or
  format suffix.

### 1.3 Exact `declaredClass` vs `ClassData.findMethod` vs `getClassData(owner).methods` (`dexkit.cpp:693-709`)
- **`declaredClass = "pkg.Cls"`** (exact non-composite string, no nested `ClassMatcher` block):
  Hits `fast_search_dex` inline on the **1 DEX** owning that class ($O(1)$ class lookup).
- **`ClassData.findMethod { ... }`**: Only populates `in_classes` and dispatches tasks across
  **every DEX** in the APK.
- **`findMethod { matcher { declaredClass { usingStrings(...) } } }`**: Re-evaluates the composite
  class matcher across every DEX/method. Split into `val cls = findClass { ... }` → then either
  `cls.methods` (metadata-only!) or `findMethod { matcher { declaredClass = cls.name; ... } }`.
- **`getClassData(owner)?.methods`**: Executes under **`EnterQueryExecution(0)`** (zero global
  warm-up, zero cross-DEX scan). Whenever you already know the declaring class and only need
  metadata filters (name, return type, param types, modifiers) or per-method lazy getters
  (`usingStrings`/`usingNumbers`/`opCodes`), cache `getClassData(owner)?.methods` once instead of
  calling `findMethod` 6 times!

### 1.4 Stop-the-World Global Warm-Up vs `EnterQueryExecution(0)` Lazy Decode (`analyze.cpp:407-417`)
- **`MethodMatcher` predicates that trigger stop-the-world global warm-up across ALL DEXes**
  (`searchPackages` does **not** prevent global table construction!):
  - `usingStrings` → `kMethodUsingString`
  - `opCodes` → `kMethodOpCodes`
  - `usingFields` / `field.readers` / `field.writers` → `kRwFieldMethod`
  - `invokeMethods` / `MethodData.invokes` → warms **BOTH** `kMethodInvoking` **AND** the full
    reverse `kCallerMethod` cross-reference across the entire APK!
- **Per-method lazy decode (`EnterQueryExecution(0)` — zero global warm-up)**:
  - `MethodMatcher.usingNumbers`
  - `MethodData.usingStrings`, `MethodData.opCodes`, `MethodData.usingNumbers` getters!
- **High-leverage pattern**:
  1. Never call `field.readers` globally when the reader lives in the same class as the writer —
     query `declaredClass = ownerClass` (1 DEX `fast_search_dex`) and inspect `candidate.usingFields`
     on the handful of candidate methods in that class.
  2. Never scan the whole APK with `findMethod { ... }.single { it.invokes.any { ... } }` when you
     already hold the target callee `MethodData` — read `callee.callers` directly ($O(1)$ lookup on
     already-built `kCallerMethod`).
  3. Avoid duplicate identical queries inside one scanner pass: memoize resolved anchor `MethodData`
     / `ClassData` / `getMethodData(descriptor)` within the pass.

### 1.5 `batchFind*UsingStrings` + Scope Filters Disables `inverted_strings` (`dex_item_batch_find.cpp:66-67,177-179`)
- If **any** `searchPackages`, `excludePackages`, or `inClasses` is set on
  `batchFindClassUsingStrings` or `batchFindMethodUsingStrings`, DexKit unconditionally disables
  the inverted string index and falls back to linear scanning.
- Keep `batchFind*UsingStrings` unscoped if you want the inverted-index speedup, or use targeted
  exact `usingEqStrings` / `declaredClass` queries when you want package scoping.

### 1.6 `DexKitCacheBridge` Kotlin Overhead & `COMP_STORE` vs `COMP_DEFLATE`
- **`getMethod(key) { ... }` vs `getMethodDirect(key) { ... }`**: `getMethod` eagerly constructs
  its Kotlin `FindMethod` DSL builder before checking the cache, even on a cache hit. Separating
  `Pass.CACHE_ONLY` (1-arg `getMethod(key)` / `getMethodDirect(key)` with no lambda) from
  `Pass.QUERY` avoids all query-DSL allocations on warm hits.
- **`COMP_STORE` vs `COMP_DEFLATE` APKs**:
  - Page-aligned uncompressed `COMP_STORE` DEX entries (e.g., `MiuiSystemUI.apk`, `subscreencenter`,
    `aicr`) are zero-copy `mmap`'d by DexKit.
  - Compressed `COMP_DEFLATE` APKs (e.g., `milink` 47 MB, `finddevice` 38 MB, `mirror` 24 MB,
    `Bilibili` 250+ MB) allocate anonymous `mmap` memory equal to **all uncompressed DEX bytes**
    and spawn `std::thread::hardware_concurrency()` unzip threads **inside `DexKitBridge.create()`
    before `setThreadNum()` can even be called**.
  - **Consequence**: Consolidating 3–6 bridges on the same `DEFLATED` APK into **1 bridge**,
    targeting only the single split APK containing the feature (e.g., 64 KB `split_auth.apk`
    instead of 73 MB base+splits), and serializing cold scans across packages (`Semaphore(1, true)`)
    yields an order-of-magnitude reduction in peak RSS and cold-boot CPU contention.
- **Android AAR build flag**: The published `org.luckypray:dexkit` Android AAR compiles native
  `Core/` with `-Oz` (size-optimized) rather than desktop `-O3`, amplifying the payoff of avoiding
  unnecessary KMP/AC-trie scans and redundant bridge opens on device.

---

## 2. DexSQL 0.1.1 Architecture & What Transfers to Android Modules

Verified from `LSPosed/dexsql-release` (`0.1.1`, `dexsql extract licenses` = 79 Rust crates):

### 2.1 Why DexSQL Is So Fast for Offline / Static APK Analysis
- **Pure Rust (`rustc 1.94.0`), zero JVM, zero SQLite, zero DuckDB, zero Arrow/DataFusion**.
- **I/O & decompression**: `memmap2` + custom `libdeflate`-derived DEFLATE decoder + `rayon`
  multi-DEX parallelism.
- **Zero-copy MUTF-8 columnar engine**: custom `winnow` SQL parser + columnar execution keeping
  DEX strings as raw MUTF-8 `Utf8View` sorted in DEX UTF-16 order (decoded only at output
  boundaries) + `Dictionary(Int8, Utf8)` low-cardinality columns.
- **SIMD & hash primitives**: `memchr`, `aho-corasick`, `hashbrown`, `phf`.
- **Demand-driven materialization & DEX-native joins**: querying metadata tables (`classes`,
  `methods`, `fields`, `strings`) never decodes Dalvik `code_item` bytecode; joins operate on
  compact integer keys `(file_id, *_idx)`; `cache.dxc2` persists parsed indexes across queries.

### 2.2 Translating Those Principles to Runtime Android Xposed Modules

| Principle (from DexSQL) | Offline / Static Tooling (Host Mac/CI) | Runtime Android Xposed Module (DexKit + API 102) |
| --- | --- | --- |
| **Never decode bytecode when metadata suffices** | Query `classes`/`methods`/`fields` before `calls`/`instructions` | Try direct reflection first for stable OEM symbols; inside DexKit prefer `getClassData(owner)?.methods` + `EnterQueryExecution(0)` getters over global `findMethod` bytecode warm-ups |
| **Persist parsed results, zero cold parse on warm path** | Reuse `cache.dxc2` across queries | `:resolver` MMKV cache with `queries=0, bridges=0, jniLoads=0` on warm hit + zero-IPC `handoffBundle` on API 102 hot reload |
| **Avoid redundant full-APK decompression** | Extract once into `dxc2` | Open **1 `DexKitBridge` per target APK** (multi-domain bundle + presence flags) and target the exact feature split APK (e.g., `split_auth.apk`) |
| **Exploit sorted `string_ids` & exact equality** | Binary search raw MUTF-8 `strings` | Exact ASCII `usingEqStrings(...)` with `findFirst = false` → `Route::Range` + 0-task DEX skip |
| **Zero unnecessary JVM/JNI allocations on hot paths** | Rust zero-copy `Utf8View` | Pure-Java `HostDescriptorReflector` (`initialize = false`, no `NativeReflect`, no `AdaptiveLoaderCache`) + per-generation `XposedReflectionCache` |
| **Never block critical startup on background validation** | Lazy per-table materialization | Async single-flight periodic SHA-256 verification when `metadataDigest` still matches; synchronous verification only on real baseline/version/metadata drift |
