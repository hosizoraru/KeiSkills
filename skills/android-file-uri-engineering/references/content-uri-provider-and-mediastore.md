# Content URIs, Providers, MediaStore, Staging & Cache Hygiene

Detailed engineering patterns for everyday Android apps and Xposed modules handling images,
documents, clipboard clips, share intents, and `FileProvider` / `MediaStore` lifecycles.

---

## 1. Opening External `content://` Safely (`acquireUnstableContentProviderClient`)

### Why `ContentResolver.openInputStream` is dangerous in system/Xposed hosts
`ContentResolver.openAssetFileDescriptor()` and `openInputStream()` acquire a **stable** reference
to the remote `ContentProvider`. If that external provider crashes, restarts, or is killed by LMK,
Android's `ActivityManagerService` kills every client holding a stable reference to it. Inside
SystemUI, `com.miui.screenshot`, `com.miui.mishare.connectivity`, or `IntentResolver`, that turns
a third-party provider crash into a host process crash.

### Pattern
```kotlin
fun openUnstableAsset(context: Context, uri: Uri): AssetFileDescriptor {
    val client = context.contentResolver.acquireUnstableContentProviderClient(uri)
        ?: throw IOException("Cannot acquire content provider: $uri")
    return try {
        client.openAssetFile(uri, "r", null)
            ?: throw IOException("Cannot open asset descriptor: $uri")
    } catch (e: RemoteException) {
        throw IOException("Content provider died while opening: $uri", e)
    } finally {
        client.close()
    }
}
```
- The client is closed immediately in `finally`; only the kernel-backed `AssetFileDescriptor`
  remains open.
- Use the same unstable client pattern for short metadata queries (`IS_PENDING`, `DISPLAY_NAME`,
  `SIZE`).

### Classifying URI Permission Failures
When `openAssetFile` or `query` throws `SecurityException`, inspect the message for
`"grantUriPermission"`, `"Permission Denial"`, or `"not exported"`:
- Treat these as explicit permission/visibility denials (do not silently retry in a tight loop).
- Distinguish them from transient `IOException` / `DeadObjectException` (`RemoteException`).

---

## 2. Multi-User MediaStore Authorities & `IS_PENDING` Publication

### Authority Validation
Android represents secondary users, work profiles, and dual apps (e.g., MIUI Dual Apps `999`) as
`<userId>@media` on `content://` URIs:
```kotlin
private val USER_MEDIA_AUTHORITY = Regex("[0-9]+@media")

fun isMediaStoreAuthority(authority: String?): Boolean =
    authority == MediaStore.AUTHORITY ||
        (authority != null && USER_MEDIA_AUTHORITY.matches(authority))
```
- Never hardcode `authority == "media"` alone (breaks dual-app / work-profile media).
- Never use loose `authority.endsWith("@media")` (accepts non-numeric / spoofed authorities).

### Checking Publication (`IS_PENDING == 0`)
OEM camera, screenshot, and download apps commonly insert a MediaStore row with `IS_PENDING = 1`
before finishing disk writes and flushing metadata. Exposing that URI early to clipboard, share,
or cross-device sync causes paste targets to read 0 bytes or `SecurityException` / `FileNotFoundException`:
```kotlin
fun isReadablePublishedMediaUri(context: Context, uri: Uri): Boolean {
    if (uri.scheme != ContentResolver.SCHEME_CONTENT) return false
    if (!isMediaStoreAuthority(uri.authority)) return true
    val client = context.contentResolver.acquireUnstableContentProviderClient(uri) ?: return false
    return try {
        client.query(uri, arrayOf(MediaStore.MediaColumns.IS_PENDING), null, null, null)?.use { c ->
            c.moveToFirst() && c.getInt(0) == 0
        } ?: false
    } catch (_: Throwable) {
        false
    } finally {
        client.close()
    }
}
```
- **Note for owner-side fallback**: the app that *owns* the pending row can still open its own
  pending URI via `openInputStream`/`openAssetFile` to stage a private `FileProvider` copy if
  needed, while other apps cannot read the pending row directly until `IS_PENDING == 0`.

### Dual-Layer Guard Against Floating-Preview / Pending-Media Clipboard Races
When OEM screenshot or capture flows write a MediaStore URI to the clipboard while keeping
`IS_PENDING = 1` until a floating preview dismisses (causing remote cross-device paste targets to
report "source file deleted" or 0 bytes):
1. **Owner-side instant publish (fast path)**: when the capture owner already supports an
   immediate-publish allowlist/flag (clearing `IS_PENDING = 0` before writing to clipboard) and the
   user has enabled cross-device clipboard sync, enable immediate publication at the source so remote
   paste succeeds instantaneously while the preview is still on screen.
2. **Publisher-side pending gate (universal fallback)**: at the outgoing sync publisher, query
   `IS_PENDING` via `acquireUnstableContentProviderClient` before dispatching:
   - **Fail-open on 0-row initial queries (`treatMissingAsDeleted = false`)**: scoped storage or
     cross-user MediaProvider visibility can return 0 rows for a valid URI owned by another user;
     never silently drop an initial publish solely on an empty cursor.
   - **Wait & replay safely when `IS_PENDING == 1`**: register a bounded-timeout `ContentObserver`
     for the pending URI; once `IS_PENDING` flips to `0`, verify the clip's `ClipDescription.timestamp`
     still matches the current clipboard (preventing stale replays from overwriting newer clips),
     and re-dispatch through the host's native handler message `what` rather than posting a module
     lambda (keeping API 102 hot reload clean).
   - **Drop truly deleted pending items**: if a previously confirmed `IS_PENDING == 1` row disappears
     during wait and the clip holds no other valid items, drop the outgoing publish rather than
     notifying remote peers with a dead URI.

---

## 3. Resolving `file://` Back to Published `content://media` + Path Unification

OEM internals (e.g., MIUI `ExportTask.mExportUri`) frequently carry `file:///storage/emulated/0/...`
even when MediaStore already published the file.

### Storage View Path Aliases
On Android 14+ / FUSE / multi-user / `Os.readlink("/proc/self/fd/N")`, the same physical file can
appear under multiple prefixes:
- `/mnt/user/0/emulated/0/...` -> `/storage/emulated/0/...` (general rule: `/mnt/user/0` -> `/storage`)
- `/mnt/pass_through/0/emulated/0/...` -> `/storage/emulated/0/...`
- `/sdcard/...` -> `/storage/emulated/0/...`
- `/mnt/appfuse/...` -> virtual AppFuse path; do **not** treat as a real filesystem path—fall back
  to `uri.path` for display only, and protect literal `+` before percent-decoding:
  ```kotlin
  URLDecoder.decode(raw.replace("+", "%2B"), StandardCharsets.UTF_8.name())
  ```

### Multi-Tier `file://` -> `content://` Resolution
1. Prefer an OEM-held published `content://media` reference if already in memory (0 extra queries).
2. Query `MediaStore.Images.Media.EXTERNAL_CONTENT_URI` by `DATA = ?` across the deduplicated
   candidate set (`rawPath`, `canonicalPath`, unified `/storage/...` alias), requiring `IS_PENDING == 0`.
3. Fallback query by `DISPLAY_NAME = ?` filtered by `RELATIVE_PATH` containing the parent folder
   name and `IS_PENDING == 0`, ordered by `_ID DESC`.
4. Last resort: stage into a minimal `FileProvider` cache directory (see Section 5).

---

## 4. Extracting URIs from Share / View Intents

Modern Android apps increasingly pass `ACTION_SEND` attachments via `intent.clipData` instead of
(or alongside) `Intent.EXTRA_STREAM`.

### Recommended Extraction Order
- **`ACTION_SEND`**:
  1. `IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java)` (or API 33+ typed `getParcelableExtra`).
  2. Fallback to `intent.clipData` (for single-item consumers, require `clipData.itemCount == 1` and read `getItemAt(0).uri`; for multi-item consumers, collect all non-null item URIs).
  3. Only fall back to `EXTRA_TEXT` when stream/clipData is absent (unless specifically prioritizing shared URLs over accompanying preview images, e.g., Chrome sharing URL + screenshot).
- **`ACTION_SEND_MULTIPLE`**: `EXTRA_STREAM` parcelable array list -> fallback to all `clipData` item URIs.
- **`ACTION_VIEW` / others**: `intent.data` -> fallback to `clipData.getItemAt(0).uri`.

---

## 5. Safe `FileProvider` Staging, Atomic Writes & Clipboard Rules

### `file_paths.xml` Least Privilege
- Only expose dedicated subdirectories you own (e.g. `<cache-path name="share_probes" path="share-probes/v1/" />` or an OEM's existing external cache share subdir with a dedicated child folder).
- **Avoid `<root-path name="root" path="." />`** outside specialized privileged installer tools.
- Drop an empty `.nomedia` file inside any image staging directory so MediaScanner never indexes
  transient copies into the user's gallery.

### Atomic Staging & `dup()`-Safe NIO Copy
1. Write to a hidden temp file (`.name.tmp`) or use `android.util.AtomicFile`.
2. When copying from an `AssetFileDescriptor`:
   - Inspect `Os.fstat(afd.fileDescriptor)`: if `OsConstants.S_ISREG(stat.st_mode)` and known
     `length > 0`, **duplicate the FD first** via `ParcelFileDescriptor.dup(afd.fileDescriptor)`
     and transfer with `FileChannel.transferTo(startOffset + pos, remaining, dstChannel)`.
   - Never wrap `afd.fileDescriptor` directly in `FileInputStream(fd).channel.use { ... }` if you
     plan to fall back to `afd.createInputStream()` on error—closing the `FileInputStream` closes
     the underlying FD!
   - If NIO fails or the descriptor is a pipe/socket (`!S_ISREG`), delete `.name.tmp` and fall back
     to buffered stream copy (`afd.createInputStream().use { ... }`).
3. Verify `tempFile.length() > 0L` (and `== expectedLength` when known) before `tempFile.renameTo(targetFile)`.
4. Delete `tempFile` and `targetFile` on any exception or `CancellationException`.
5. Validate `!contentResolver.getType(stagedUri).isNullOrBlank()` before publishing.

### Clipboard Publication Invariants
- Always call `ClipboardManager.setPrimaryClip` while the originating `Activity` / IME / host
  window holds focus (or via system privileged `setPrimaryClipAsPackage` inside `IntentResolver`).
- Grant explicit `FLAG_GRANT_READ_URI_PERMISSION` to known cross-device sync / active IME targets
  when publishing a private `FileProvider` URI (e.g., `com.milink.service`, default IME).
- Never publish third-party ephemeral `FileProvider` URIs from an intermediary sheet (e.g.,
  `IntentResolver`) without delegating to the owner or staging—closing the sheet revokes the grant
  and leaves a dangling unpasteable clip.
- Never read `ClipboardManager.primaryClip` from background threads, startup hooks, or periodic
  cache cleaners (Android 10+ denies access and spams `ClipboardService: Denying clipboard access`).

---

## 6. Single-FD Image Decoding (`ImageDecoder`) vs Repeated `openInputStream`

Avoid opening the same `content://` URI multiple times for bounds, bitmap decode, and EXIF
orientation (3 Binder IPCs, 3 provider opens, TOCTOU window if the file changes mid-read).

On API 28+ (and API 31+ `Callable<AssetFileDescriptor>`):
```kotlin
fun decodeThumbnailSingleOpen(context: Context, uri: Uri, maxEdgePx: Int): Bitmap {
    val afd = openUnstableAsset(context, uri)
    var handedOff = false
    return try {
        val source = ImageDecoder.createSource {
            handedOff = true
            afd
        }
        ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE // safe for Notification/Canvas/Binder
            val w = info.size.width
            val h = info.size.height
            if (w > 0 && h > 0 && maxOf(w, h) > maxEdgePx) {
                val scale = maxEdgePx.toFloat() / maxOf(w, h).toFloat()
                decoder.setTargetSize(
                    (w * scale).toInt().coerceAtLeast(1),
                    (h * scale).toInt().coerceAtLeast(1),
                )
            }
        }
    } finally {
        if (!handedOff) runCatching { afd.close() }
    }
}
```
- `ImageDecoder` decodes directly from the single `AssetFileDescriptor`, applies EXIF rotation
  automatically, scales without an extra rotated-bitmap copy, and closes the `AssetFileDescriptor`
  when decoding completes (the `handedOff` guard ensures no FD leak if `createSource` throws early).

---

## 7. Deletion Hygiene & Process-Bounded Cache Sweeping

### Deleting Files Without MediaStore Ghost Rows
```kotlin
fun deleteFileAndMediaRow(context: Context, path: String): Boolean {
    val file = File(path)
    if (!file.exists()) return false
    val deleted = file.delete()
    if (deleted) {
        try {
            context.contentResolver.delete(
                MediaStore.Files.getContentUri("external"),
                "${MediaStore.MediaColumns.DATA} = ?",
                arrayOf(file.absolutePath),
            )
        } catch (_: SecurityException) {
            // Physical deletion already succeeded; MediaStore row may belong to another UID/provider.
        } catch (_: Throwable) {
        }
    }
    return deleted
}
```
- For `content://` URIs, prefer `contentResolver.delete(uri, null, null) > 0`.
- For `file://` URIs, never pass `file://` to `contentResolver.delete` (returns 0 or throws);
  use physical delete + best-effort MediaStore cleanup above.

### Safe Cache Sweeping (`AutoCacheSweeper` Pattern)
When sweeping app or module staging caches on startup/reload/timer:
- Snapshot `val processStartTime = System.currentTimeMillis()` (or track `lastStagedFileName` +
  `lastStagedAtMs` in memory).
- Skip any file with `file.lastModified() >= processStartTime`, active in-memory lease names,
  `.nomedia`, `.lck`/`.lock`, and log directories.
- Revoke any `FileProvider` URI grants (`context.revokeUriPermission(uri, FLAG_GRANT_READ_URI_PERMISSION)`)
  before deleting expired staged files.
- Enforce both TTL (`RETENTION_MS`) and count cap (`MAX_STAGED_FILES`) so storage never grows
  unbounded.

---

## 8. Cross-Process Background `FileProvider` Handoff & Privileged Share Delegation

### Zero-Main-Process-Wake Background `FileProvider` Handoff (`:bg` -> `:resolver`)
When two signature-trusted apps exchange binary media (such as `<= 8 MiB` cross-network clipboard
images) without waking either app's heavy Compose/main UI process:
- Declare dedicated `FileProvider` subclasses pinned to each app's lightweight background process
  (`android:process=":bg"` on sender, `android:process=":resolver"` on receiver; `exported="false"`,
  `grantUriPermissions="true"`, minimal `<cache-path>` allowlist, `.nomedia` in staging dirs).
- Never serialize raw image bytes into a Binder `Bundle` (1 MiB transaction limit + OOM risk).
  Stage atomically (`.tmp` -> `renameTo`) in the sender's `:bg` cache, grant read permission only
  to the verified target package (`FLAG_GRANT_READ_URI_PERMISSION`), pass the `content://` URI
  over Binder, and revoke the URI grant + delete the sender's transient file in a `finally` block
  as soon as the receiver's `call()` returns.
- Override `FileProvider.getType(uri)` explicitly for `.png`, `.jpg`/`.jpeg`, `.webp`, and `.heic`
  so Android never falls back to `application/octet-stream` when MIME tables omit newer extensions.
- Validate magic bytes on **both** sender and receiver (rejecting SVG, HTML, and truncated/unknown
  headers) and enforce an explicit byte cap while streaming so malformed payloads cannot exhaust
  disk or memory.

### `Binder.clearCallingIdentity()` Inside `ContentProvider.call()`
Inside a receiving `ContentProvider.call()`, Binder executes with the remote caller's UID:
```kotlin
val callerPackages = enforceAuthorizedCaller()
val token = Binder.clearCallingIdentity()
try {
    val stagedUri = stager.stageAndPublishToClipboard(context, sourceUri, mimeType)
    // opens sourceUri via acquireUnstableContentProviderClient + calls ClipboardManager.setPrimaryClip
} finally {
    Binder.restoreCallingIdentity(token)
}
```
- Always clear calling identity **after** verifying caller signature/permission and **before**
  calling `acquireUnstableContentProviderClient` or `ClipboardManager.setPrimaryClip`, so URI
  grant verification and clipboard attribution run under the receiving app's own UID/package.
- On the receiver side, retain staged clipboard images behind a bounded cache (e.g., max 3 files,
  10-minute TTL) and call `revokeUriPermission` before deleting expired files.

### Zero-Copy Share Delegation from Privileged System Share Hosts
Inside privileged share hosts (such as `com.android.intentresolver`), avoid duplicating shared
files into an intermediate cache when forwarding to a trusted companion app:
- Build the target `ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent carrying the original `clipData`
  and `FLAG_GRANT_READ_URI_PERMISSION`.
- Launch via `Activity.startActivityAsCaller(intent, options, ignoreTargetSecurity = true, userId)`
  so the system grants the companion direct read access to the originating app's `content://` URIs
  with zero extra disk copies and without triggering cross-caller permission denials.
