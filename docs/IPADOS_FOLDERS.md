# iPad Files folder provider

Implementation: `SecurityScopedFolderStore.swift`, using Foundation and CryptoKit only. This is real native source, not a mock. **It has not compiled or run on an Apple device** because Xcode, an Apple SDK and physical hardware are unavailable in the development environment. File Provider behavior, iCloud/NAS coordination, suspension, bookmark renewal and power-loss recovery require device verification before distribution.

## Native contract

The Flutter plugin owns `UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)` and calls `makeBookmark(for:)` only after an explicit user folder choice. Dart receives an opaque UUID reference and display name; it never receives an external path and never accesses a picked folder with Dart File APIs.

`SecurityScopedFolderStore(event:)` has these methods:

| Native method / proposed channel method | Arguments | Return |
| --- | --- | --- |
| `makeBookmark(for:)` / `folderPick` | Native picker URL; no external path from Dart | `{bookmarkId,name}` |
| `destinations()` / `folderDestinations` | none | list of saved `{bookmarkId,name}`; existence is not a connectivity probe |
| `list` / `folderList` | `bookmarkId`, relative `path` default empty | entries `{key,name,isDirectory,bytes}`; nonrecursive |
| `stat` / `folderStat` | `bookmarkId,key,includeHash` default false | `{exists:false}` or `{exists:true,key,bytes,sha256?}` |
| `readMetadata` / `folderReadMetadata` | `bookmarkId,key,maxBytes` default/max 1,048,576 | `Data`; adapter uses `FlutterStandardTypedData(bytes:)` |
| `uploadFile` / `folderUpload` | `operationId,bookmarkId,localPath,key,expectedSha256,bytesPerSecond?` | copy result below |
| `downloadFile` / `folderDownload` | same named arguments | copy result below |
| `cancel` / `folderCancel` | `operationId` | null |

`makeBookmark`/`destinations` are synchronous small metadata operations. Listing, hashing, coordination, reading and copying run asynchronously on one utility worker. `cancel` is synchronized separately and cancels an in-flight coordinator or copy. Callers must retain the store throughout operations.

Copy results: `{key,bytes,sha256,resumedFromBytes,reused,integrity:'sha256',confirmation:'coordinatedDestination'}`. Counts are actual bytes and `resumedFromBytes` is the previously durable offset. A matching existing final file is verified and reused; differing content is a conflict, never an overwrite. Data is copied as normal files. Ordinary sidecar names such as `Part001.mp4.studio.json` are permitted; the Dart provider can publish a versioned index sidecar after the MP4 data file using the same primitive with its own stable operation ID. No recording index is fabricated by the native copy layer.

Events use `{type:'folderProgress',operationId,bytes,totalBytes?,confirmedBytes?,phase}`. Phases are `waitingForProvider`, `copying`, `verifying`, and `completed`. Waiting events have no invented total. Copying events are emitted at most approximately ten per second, with actual writes and the last durable checkpoint reported separately. A `folderMaintenance` event reports noncritical journal cleanup failure after a verified publication; the recording itself remains present.

## Scope, names and atomicity

Apple's iOS directory-access workflow uses `.minimalBookmark`, resolution with `.withoutUI`, and balanced `startAccessingSecurityScopedResource`/`stopAccessingSecurityScopedResource` per operation. macOS-only `.withSecurityScope` options are deliberately absent. Bookmark data, descriptors and copy journals reside under this app's Application Support/FolderProvider with complete file protection. A locked device, revoked access, stale unresolvable bookmark, missing provider or changed folder yields a visible error; the user can explicitly select the folder again. A stale bookmark is refreshed while its valid scope is held. Picking an app-owned folder is allowed when no external security scope is needed.

Every external read/write is coordinated. The implementation uses the URLs returned by NSFileCoordinator's accessor rather than assuming that File Provider URLs remain unchanged. Operations never run a subprocess or bypass the sandbox. Local source/destination files must be under app Documents/Application Support. Dot traversal, control characters, backslashes, colons, excessively long components and symlinks are rejected. Remote keys are relative to the selected folder. The `.media-workspace-` marker is reserved for app temporary files and excluded from enumeration. Listing is nonrecursive so the Dart provider must bound any recursive index scan.

Copying uses 1 MiB chunks and one utility worker. It writes to an adjacent hidden partial, synchronizes approximately every 8 MiB, then atomically records the confirmed offset in an app-owned journal. Resume validates the operation/source identity and compares the retained prefix byte-for-byte with the source before continuing. Data beyond the last confirmed offset is truncated only in the app's own partial file. After completion it hashes the destination partial with SHA-256, verifies the immutable source's size/modification time, and renames the complete partial to the normal final name within the same directory. Originals are never removed. Cancellation or failure keeps the journal and partial for retry; provider-confirmed mismatches remain visible and require a new transfer instead of silently overwriting files.

These are filesystem-level integrity and publication guarantees, **not proof that a third-party File Provider has completed network replication**. iCloud and other providers control their own cloud synchronization/hydration and may later remove or fail to upload content. The result explicitly confirms a coordinated, verified destination copy. Never describe it as guaranteed permanent remote backup. An optional `bytesPerSecond` paces this app's chunk throughput with monotonic time and cancellation checks at 100 ms or less. It cannot cap background synchronization or source hydration performed independently by the operating system/provider. Streaming network priority should conservatively pause these copies if an enforceable network budget is needed.

## Upstream inspected

Reviewed official Apple sources on 2 December 2026:

- [Providing access to directories](https://developer.apple.com/documentation/uikit/providing-access-to-directories): iOS folder picker, `.minimalBookmark`, scope lifetime and coordinator workflow.
- [NSURL security-scoped URLs](https://developer.apple.com/documentation/foundation/nsurl): release scope after every successful start; avoid leaking kernel resources.
- [NSFileCoordinator read/write coordination](https://developer.apple.com/documentation/foundation/nsfilecoordinator/coordinate(readingitemat:options:writingitemat:options:error:byaccessor:)): synchronous accessor contract, canonical lock ordering, authoritative returned URLs and cancellation.
- [minimalBookmark](https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/minimalbookmark) and [withoutUI](https://developer.apple.com/documentation/foundation/nsurl/bookmarkresolutionoptions/withoutui): exact options and iOS availability checked in Apple's documentation JSON.

Required hardware validation: permission revocation/reselection, device lock/unlock, external storage removal, NAS/iCloud offline cases, large-file hydration/cancellation, two-device concurrent publication conflicts, resume after termination at every checkpoint boundary, corrupted partial/journal handling, differing existing file preservation, sidecar publication interruption, provider rename behavior, and two-hour capture plus paced sharing under thermal/storage pressure. No native or provider test is marked passed without this evidence.
