---
name: android-file-uri-engineering
description: >-
  Design, implement, optimize, and audit Android file, URI, ContentProvider, MediaStore,
  FileProvider, ParcelFileDescriptor/AssetFileDescriptor, clipboard/share attachment, cache
  lifecycle, and large-file zero-copy/streaming pipelines in regular Android apps and Xposed
  host processes. Use whenever handling `file://` vs `content://` URIs, fixing
  `FileUriExposedException` or `SecurityException` (`grantUriPermission` / `Permission Denial`),
  reading external `ContentProvider`s via `acquireUnstableContentProviderClient`, resolving
  MediaStore `IS_PENDING` / `N@media` multi-user authorities / `/mnt/user/0` & `/mnt/appfuse`
  path aliases / post-delete ghost rows, staging delete-after-copy/share attachments via
  `FileProvider`, using single-FD `ImageDecoder` instead of repeated `openInputStream`, or
  building large-file descriptor slices, `FileChannel.transferTo` zero-copy staging,
  `ProxyFileDescriptorCallback`, heap-bounded `SeekableBlockCache`, HTTP Range + Strong ETag
  streaming, or process-start-bounded cache sweepers.
---

# Android File, URI, Provider & Large-File Engineering Guide

Battle-tested Android file/URI engineering rules synthesized from modern Android/HyperOS host
debugging (KeiMi) and large-file zero-copy/streaming patterns (InstallerX-Revived).

---

## Core Iron Rules

1. **Never publish `file://` across process boundaries — ever.**
   Never put `file://` into `ClipData.newUri`, `Intent.EXTRA_STREAM`, `Intent.data`, or cross-app
   broadcasts (`FileUriExposedException` under `StrictMode.VmPolicy`). Always resolve to a
   published `content://media` URI (`IS_PENDING == 0`) or stage into a minimal-allowlist
   `FileProvider` (`content://...`), and enforce a hard `uri.scheme == "content"` guard right
   before IPC publication.

2. **Decouple *Source Identity* from *Materialized / Published Handle*.**
   Keep the original URI/path (used for deduplication, user display, keep-both checks, and
   post-success deletion) separate from the handle actually handed to readers or downstream apps
   (e.g., an open `AssetFileDescriptor`, a `MediaStore` content URI, or a temporary `FileProvider`
   cache copy). Materialize to disk only when a consumer genuinely requires a local path or when
   the original will be deleted.

3. **Open external `content://` via `acquireUnstableContentProviderClient` — especially inside Xposed/system hosts.**
   `ContentResolver.openInputStream` / `openAssetFileDescriptor` acquires a **stable** provider
   reference: if the remote provider crashes or is killed, AMS kills your client process too.
   Acquire an **unstable** `ContentProviderClient`, open the `AssetFileDescriptor` (or run your
   bounded `query`), close the client immediately in `finally`, and retain only the kernel FD.

4. **Never assume a `content://` URI is readable, seekable, published, or single-user.**
   - **MediaStore authority**: accept both `"media"` and strict `Regex("[0-9]+@media")` (work
     profile / dual apps); reject loose `endsWith("@media")` spoofing.
   - **Publication race**: check `MediaStore.MediaColumns.IS_PENDING == 0` before exposing a
     newly written MediaStore URI to clipboard/share/sync consumers.
   - **Share intent extraction**: on `ACTION_SEND`, inspect `EXTRA_STREAM` first, then fall back
     to single-item `intent.clipData` when `EXTRA_STREAM` is absent.
   - **Path aliases**: unify `/mnt/user/0/...` -> `/storage/...`, `/mnt/pass_through/0/...` ->
     `/storage/...`, and `/sdcard/...` -> `/storage/emulated/0/...`; protect literal `+` before
     `URLDecoder.decode`.

5. **Open once, inspect via FD (`Os.fstat` + `S_ISREG`), and copy via kernel `transferTo` with a safe fallback.**
   - Never open the same `content://` URI 3 times for bounds, decode, and EXIF (wastes Binder IPCs
     and introduces TOCTOU). Prefer a single `AssetFileDescriptor` + `ImageDecoder.createSource`
     (which handles EXIF orientation + target sizing in one pass) or `ParcelFileDescriptor.dup()`.
   - Probe size in priority order: `afd.declaredLength` (0 IPC) -> single `query(OpenableColumns.SIZE, DocumentsContract.Document.COLUMN_SIZE)` -> `Os.fstat(fd)` only when `OsConstants.S_ISREG(stat.st_mode)` and `startOffset == 0`.
   - When staging via `FileChannel.transferTo`, `ParcelFileDescriptor.dup()` the FD first so an
     early channel failure/close never breaks the fallback `afd.createInputStream()` copy; verify
     exact length / `> 0` bytes and commit atomically (`tempFile.renameTo(targetFile)` or `AtomicFile`).

6. **Delete in strict order and never leave MediaStore ghost rows.**
   - Perform deletion **only after** the copy/share/install target has succeeded.
   - If deleting a physical file on shared storage (`file.delete()`), follow up with a best-effort
     `contentResolver.delete(MediaStore.Files.getContentUri("external"), "_data=?", arrayOf(path))`
     and catch cross-UID `SecurityException` separately so a successful file delete is never
     misreported as failure.

7. **Sweep caches using local timestamps (`processStartTime` / in-memory lease), never background clipboard/system probes.**
   Never query `ClipboardManager.primaryClip` from background timers or startup hooks (Android 10+
   logs `ClipboardService: Denying clipboard access`). Protect active files via an in-memory lease
   or `file.lastModified() >= processStartTime`, keep `FileProvider` `file_paths.xml` scoped to
   explicit minimal subdirectories (never `<root-path>` in general apps/modules), and place `.nomedia`
   in image staging directories.

8. **Scale up to zero-copy descriptors & streaming only when file sizes warrant it.**
   For multi-tens-of-MB to GB archives/binaries (e.g., installers, OTA images, remote media),
   avoid mandatory full-file caching: use retained `AssetFileDescriptor` + positional
   `SeekableByteChannel`, `subrange()` slices for `STORED` ZIP entries,
   `StorageManager.openProxyFileDescriptor` + `ProxyFileDescriptorCallback` + heap-budgeted
   `SeekableBlockCache` backed by HTTP Range + Strong `ETag` (`If-Match`). For small screenshots
   and ordinary share attachments, keep the pipeline lean (YAGNI).

---

## Quick Triage Decision Table

| Symptom | Likely Root Cause | First Check & Fix |
| --- | --- | --- |
| `FileUriExposedException` on copy / share | Raw `file://` passed to `ClipData.newUri` or `Intent` | Resolve published `content://media` (`IS_PENDING == 0`) or stage through `FileProvider`; enforce `scheme == "content"` guard. |
| Paste / MiLink / receiver gets empty or unreadable image right after capture | MediaStore row still has `IS_PENDING = 1` (e.g. during screenshot floating preview) | Combine owner-side instant publish (`IS_PENDING = 0`) when enabled with a publisher-side pending gate (fail-open on 0-row initial query, `ContentObserver` wait + timestamp-verified native-message replay, drop confirmed-deleted rows). |
| Host process dies right after reading a third-party `content://` URI | Stable `ContentResolver.open*` client crashed with remote provider | Switch to `acquireUnstableContentProviderClient` + `openAssetFile` + `client.close()` in `finally`. |
| `SecurityException: Permission Denial / grantUriPermission / not exported` | Missing `FLAG_GRANT_READ_URI_PERMISSION`, revoked ephemeral `FileProvider` grant, or package visibility block | Classify explicitly; never copy third-party ephemeral `FileProvider` URIs without staging/delegation. |
| Work-profile / dual-app photo rejected by URI validator | Authority hardcoded to `"media"` | Accept `authority == "media" || Regex("[0-9]+@media").matches(authority)`. |
| Gallery shows blank/broken thumbnail after deleting a file | Physical `file.delete()` left stale MediaStore row | Run best-effort `MediaStore.Files` `_data=?` cleanup while tolerating cross-UID `SecurityException`. |
| `ClipboardService: Denying clipboard access` in logcat | Background cache prune or startup hook reading `primaryClip` | Replace clipboard probing with in-memory `lastStagedFileName` / `processStartTime` retention boundary. |
| Fallback stream copy fails after `FileChannel.transferTo` throws | `FileInputStream(afd.fileDescriptor).channel.use` closed the shared FD | `ParcelFileDescriptor.dup(afd.fileDescriptor)` before creating the NIO channel so `afd` remains open for fallback. |
| Large archive/remote file OOMs or stalls on copy before inspection | Eager full-file buffering / mandatory cache copy | Switch to descriptor-backed `SeekableByteChannel`, heap-bounded `SeekableBlockCache`, and lazy materialization. |

---

## Decision Workflow

1. **Classify the URI & ownership first**: `file://` vs `content://media` (incl. `N@media`) vs
   own `FileProvider` vs third-party ephemeral `FileProvider` vs `http(s)://`.
2. **Choose the lightest valid access tier**:
   - *Published `content://media` (`IS_PENDING == 0`) + retained*: zero-copy direct use.
   - *Delete-after-action or non-content source*: stage to minimal `FileProvider` dir (`.nomedia`,
     atomic commit, `dup()` + `transferTo` with stream fallback).
   - *Read-only local inspection (thumbnails, metadata)*: single unstable client -> single FD ->
     `ImageDecoder` or single-pass reader.
   - *Large archives / remote binaries (> tens of MB)*: retained FD + positional
     `SeekableByteChannel` + lazy materialization (see reference 2).
3. **Verify failure & cleanup boundaries**: ensure every temp file is deleted on error/cancellation,
   every `ContentProviderClient` / `AssetFileDescriptor` / `HandlerThread` closes deterministically,
   and unit tests cover URI/authority/path-alias edge cases.

---

## Deep-Dive References (Load On Demand)

- **[references/content-uri-provider-and-mediastore.md](./references/content-uri-provider-and-mediastore.md)**:
  Detailed patterns for `acquireUnstableContentProviderClient`, `FileProvider` security & staging,
  `MediaStore` `IS_PENDING` / `N@media` / post-delete cleanup, `Intent` URI extraction, path
  unification (`/mnt/user/0`, `/sdcard`, `/mnt/appfuse`, `+` decoding), Clipboard/Share rules,
  single-FD `ImageDecoder`, and `AutoCacheSweeper`.
- **[references/large-files-descriptors-and-streaming.md](./references/large-files-descriptors-and-streaming.md)**:
  Complete architecture & code patterns for large files distilled from `InstallerX-Revived`:
  `AssetFileDescriptor` + `Os.fstat` + `S_ISREG`, `ParcelFileDescriptor.dup()` & positional
  `SeekableByteChannel`, `FileChannel.transferTo` chunked copy, `subrange()` ZIP entry views,
  `StorageManager.openProxyFileDescriptor` + `ProxyFileDescriptorCallback`, heap-bounded
  `SeekableBlockCache`, HTTP Range + Strong `ETag` (`If-Match`) + `ExpectedLengthInputStream`,
  multi-threaded `RandomAccessFile` downloads, deferred materialization, and seekable ZIP parsing.
