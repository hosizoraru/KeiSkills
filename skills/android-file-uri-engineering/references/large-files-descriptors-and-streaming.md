# Large Files, Zero-Copy Descriptors, Seekable Archives & Remote Streaming

Architectural reference distilled from `InstallerX-Revived` (`SourceResolver`, `DataEntity`,
`IOUtil`, `SeekableBlockCache`, `OkHttpNetworkResolver`, `RemoteSourceIdentity`,
`AnalysisSourceMaterializer`, `ModuleSourceMaterializer`, `CommonsZipFileProvider`,
`SeekableZipReader`).

Apply these patterns when handling **multi-tens-of-MB to multi-GB** local archives, `content://`
documents, or remote HTTP payloads where mandatory full-file copying would stall UX, spike flash
wear, or exhaust storage/RAM. Skip them for small images/clips.

---

## 1. Descriptor-Backed Zero-Copy Access (`AssetFileDescriptor` -> Positional `SeekableByteChannel`)

Instead of blindly copying every `content://` URI to `cacheDir` before inspection:

### Step 1: Open via Unstable Client and Validate Regular-File Range
```kotlin
val afd = openUnstableAsset(context, uri)
val stat = Os.fstat(afd.fileDescriptor)
require(OsConstants.S_ISREG(stat.st_mode)) { "Pipe/socket descriptor is not seekable" }

val offset = afd.startOffset
require(offset >= 0L)
val length = if (afd.declaredLength != AssetFileDescriptor.UNKNOWN_LENGTH) {
    afd.declaredLength
} else {
    stat.st_size - offset
}
require(length > 0L)
if (stat.st_size > 0L) {
    require(offset <= stat.st_size && length <= stat.st_size - offset)
}
// Android 9–10 quirk: platform consumers require whole-file descriptors (offset == 0 && length == st_size).
```
- Probe **1 byte** through a positional read before declaring the descriptor seekable (some custom
  providers claim `S_ISREG` but fail positional `pread`).
- Retain the `AssetFileDescriptor` in a session-scoped `Closeable` registry (closed deterministically
  on cancel/finish) rather than leaking FDs globally.

### Step 2: Concurrency-Safe `dup()` + Positional `FileChannel.read(dst, pos)`
Multiple readers (e.g., manifest parser, signature verifier, icon extractor, installer stream)
must not clobber a shared file offset:
```kotlin
fun openChannel(range: ContentRange): SeekableByteChannel {
    val dup = ParcelFileDescriptor.dup(afd.fileDescriptor)
    val input = ParcelFileDescriptor.AutoCloseInputStream(dup)
    return PositionalFileDescriptorChannel(input, range.offset, range.length)
}
```
- `PositionalFileDescriptorChannel` maintains its own `position` and calls
  `fileChannel.read(destination, startOffset + position)` (POSIX `pread` semantics — does not
  mutate the kernel file description's shared seek offset!).
- Always clamp `destination.limit(destination.position() + bytesToRead)` in `try/finally` so a
  subrange reader can never read past `startOffset + rangeLength`.

### Step 3: Three-Tier Content-Length Resolution
When `afd.declaredLength == AssetFileDescriptor.UNKNOWN_LENGTH`:
1. **`afd.declaredLength`** (0 IPC, exact for sub-asset offsets).
2. **Single combined `ContentResolver.query`** requesting both `OpenableColumns.SIZE` and
   `DocumentsContract.Document.COLUMN_SIZE` in one Binder IPC.
3. **`Os.fstat(fd)` fallback** *only* when `OsConstants.S_ISREG(st_mode)` and `afd.startOffset == 0L`
   (never trust `st_size` on pipes/sockets or nonzero `startOffset` slices).

---

## 2. Kernel-Space Chunked Transfer (`FileChannel.transferTo`) with Safe Fallback

When a descriptor is non-seekable or a consumer genuinely needs a local file:
- Use **16 MB chunks** (`CHUNK_SIZE = 16L * 1024 * 1024`) with `srcChannel.transferTo(sourceOffset + pos, count, dstChannel)` to leverage kernel `sendfile()` while still allowing cooperative cancellation (`currentCoroutineContext().isActive`) and throttled UI progress updates (`>= 200ms`).
- Always **`ParcelFileDescriptor.dup(afd.fileDescriptor)`** before creating `FileInputStream(dup.fileDescriptor).channel` so if `transferTo` throws (e.g., `EINVAL` on a virtual FUSE/pipe FD), closing the channel does **not** close `afd`, allowing clean fallback to `afd.createInputStream()` with a **1 MB** copy buffer (`COPY_BUFFER_SIZE = 1024 * 1024`).
- Delete any partial temp file before falling back or on `CancellationException`/failure.

---

## 3. Zero-Copy `subrange()` Slices for `STORED` Archive Entries

For container formats (`.xapk`, `.apks`, `.apkm`, `.zip`) containing uncompressed (`ZipEntry.STORED`) inner payloads:
1. Resolve the entry's raw `(dataOffset, compressedSize)` once from archive metadata (without inflating).
2. Create a child `FileDescriptorEntity` via `parent.subrange(relativeOffset, subrangeLength)`:
   - Adjusts `startOffset = parent.startOffset + relativeOffset`, `length = subrangeLength`.
   - Wraps `parent.openChannel()` in a `BoundedSeekableByteChannel`.
   - **Shares `descriptorFactory`** (for platform APIs that accept `(FileDescriptor, offset, length)` directly) and **preserves `source = parent.source`** (so grouping, UI identity, and post-success deletion always trace back to the top-level container, never a slice).
3. For `DEFLATED` / `XZ` entries, construct a `FileSliceInputStream(parent, dataOffset, compressedSize)` feeding the decompressor and wrap with a `CrcVerifyingInputStream` to verify both `uncompressedSize` and `CRC32` at EOF.

---

## 4. Virtual Seekable FD Over Network/Custom Backends (`ProxyFileDescriptorCallback`)

When a platform API demands a real `FileDescriptor` (e.g., `AssetManager` / `PackageParser` /
native library) but the bytes live behind HTTP Range or another non-file backend:

```kotlin
val storageManager = context.getSystemService(StorageManager::class.java)
val thread = HandlerThread("Range-Proxy-FD").apply { start() }
val callback = object : ProxyFileDescriptorCallback() {
    override fun onGetSize(): Long = contentLength
    override fun onRead(offset: Long, size: Int, data: ByteArray): Int =
        blockCache.read(offset, size, data)
    override fun onRelease() {
        thread.quitSafely()
    }
}
val pfd = try {
    storageManager.openProxyFileDescriptor(
        ParcelFileDescriptor.MODE_READ_ONLY,
        callback,
        Handler(thread.looper),
    )
} catch (e: Exception) {
    thread.quitSafely()
    throw e
}
```
**Critical invariants**:
- Always run the callback on a dedicated `HandlerThread` (never the main thread — kernel FUSE read
  callbacks block synchronously!).
- Always `thread.quitSafely()` in `onRelease()` **and** in the `catch` block if
  `openProxyFileDescriptor` itself throws, preventing thread leaks.
- Back `onRead` with a bounded block cache so small 4 KB kernel reads do not trigger a storm of
  tiny HTTP Range requests.

---

## 5. Heap-Budgeted `SeekableBlockCache`

Coalesce scattered positional reads (e.g., ZIP EOCD + Central Directory + manifest + signing block)
into fixed aligned blocks (e.g., `1 MB`) stored in an access-ordered `LinkedHashMap` (LRU):
```kotlin
fun calculateRuntimeRangeCacheBudget(
    maximumBytes: Int,
    maxHeapBytes: Long,
    allocatedHeapBytes: Long,
    blockSize: Int,
): Int {
    val available = (maxHeapBytes - allocatedHeapBytes).coerceAtLeast(blockSize.toLong())
    // Reserve 7/8 of remaining heap for parsing, bitmaps, networking, and UI.
    val safeBudget = (available / 8L).coerceAtLeast(blockSize.toLong())
    return minOf(maximumBytes.toLong(), safeBudget).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
}
```
- Enforce exact block length on every `loadBlock` (`data.size == expectedSize`, otherwise throw
  `IOException`).
- Call `blockCache.clear()` immediately before switching from random-access analysis to a full
  sequential download/install stream so cached analysis blocks are freed for the transfer phase.

---

## 6. Safe HTTP Range Streaming & Multi-Threaded Downloads

### Preflight & Strong Validator Pinning
1. Send a 4-byte probe `Range: bytes=0-3` with `Accept-Encoding: identity` (prevents transparent
   gzip from corrupting byte offsets and `Content-Length`).
2. Verify:
   - Status is `206` and `Content-Range` strictly matches `bytes 0-3/<total>`.
   - Magic bytes match expected container (e.g., ZIP `PK\x03\x04`).
   - Response exposes a **strong `ETag`** (non-empty and **not** prefixed with `W/`). Reject weak
     ETags for range-based streaming because byte ranges are not guaranteed identical across builds.
3. Pin `RemoteSourceIdentity(finalUrl, contentLength, strongEtag)`:
   - Every subsequent Range or sequential request sends `If-Match: <etag>` to `finalUrl`.
   - Every response validates: no unexpected redirect (`response.request.url == identity.url`),
     matching `ETag`, exact `Content-Range`, and exact byte count via `ExpectedLengthInputStream`
     (throws `EOFException` on early truncation and `IOException` if stream exceeds `expectedLength`).

### Multi-Threaded `RandomAccessFile` Downloads
- Scale thread count dynamically by `(fileSize, NetworkType)` (1 thread for `< 5 MB`, capped by
  `fileSize / MIN_CHUNK_SIZE` where `MIN_CHUNK_SIZE = 2 MB`, conservative on cellular vs Wi-Fi/Ethernet).
- Pre-allocate once: `RandomAccessFile(destFile, "rw").use { it.setLength(totalSize) }`.
- In each chunk worker: **require `response.code == 206`**. If a server ignores `Range` and
  returns `200 OK`, abort immediately with `RangeNotSupportedException`, delete `destFile`, and
  fall back to single-threaded download (otherwise N threads overwrite the file with N full copies).
- Throttle progress emission with lock-free `AtomicLong` + `AtomicInteger` (`compareAndSet` per 1%
  step) instead of acquiring a mutex on every buffer read.

---

## 7. Deferred & Policy-Controlled Materialization

Keep sources descriptor-backed as long as possible, and materialize to a local file only at explicit
boundaries:
- **Path-only consumers** (e.g., root CLI module installers): wrap in a deferred entity and
  materialize right before execution, verifying `copiedSize == expectedSize` and preserving
  `source = data.getSourceTop()`.
- **Retained source replacement**: when analysis discovers an archive cannot be parsed purely via
  range requests (e.g., compressed multi-entry scan), check an explicit materialization policy +
  identity key, materialize once into `cacheDir`, verify `retainedFile.length() == source.length`,
  replace the session entry while keeping `this.source = originalSource`, and delete the file on
  any failure or cancellation.

---

## 8. Fast & Resilient Seekable ZIP Inspection

- **Lazy local headers**: when using Apache Commons Compress `ZipFile`, pass
  `setIgnoreLocalFileHeader(true)` and fallback charset `Cp437` (UTF-8 EFS entries still decode as
  UTF-8) so opening metadata only reads EOCD + Central Directory—critical for huge APKs or HTTP
  Range channels.
- **Channel lock discipline**: with lazy local headers, opening one entry seeks the underlying
  channel to resolve its local header while another entry's stream may be reading; wrap entry open
  + `InputStream` operations under a shared archive monitor (`LockedEntryInputStream`).
- **Local-header-only fallback (`SeekableZipReader`)**: when Central Directory is damaged/truncated
  in non-strict containers, walk local file headers sequentially via `SeekableByteChannel`, jumping
  by `dataOffset + compressedSize` without inflating payloads—strictly rejecting data-descriptor
  entries (whose sizes aren't known upfront) and bounding `MAX_ENTRY_COUNT` / `MAX_METADATA_BYTES`
  against zip-bomb metadata DoS.
