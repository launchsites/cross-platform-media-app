# Storage and durable transfers

`studio_storage` is independent of capture engines and application UI. It implements local-folder and native security-scoped folder providers, a durable upload/download queue, final recording manifests, and a SQLite v1 migration. A mounted network share can be selected as the folder. There is no required server.

## Application integration

```dart
final db = TransferDatabase.open(queueDatabasePath);
final provider = LocalFolderProvider(id: stableProviderId, root: Directory(selectedFolder));
final queue = TransferQueue(database: db, providers: {provider.id: provider});
queue.recoverInterrupted();
queue.start();
// Only after explicit workspace sharing opt-in and native finalisation + validation:
queue.enqueueUpload(
  id: segmentTransferUuid,
  providerId: provider.id,
  sourcePath: finalizedMp4Path,
  remoteKey: '$recordingUuid/Part001.mp4',
  metadata: versionedRecordingMetadata,
);
// Pause/retry/cancel use the job ID. Listen to changes; initial snapshot is jobs.
await queue.close();
db.close();
```

The application must persist the provider's stable ID and selected path separately; credentials never belong in this queue. `start()` starts only already queued files. It does not opt the user into sharing. Do not enqueue an active recording file. A shared file must be a closed, validated MP4 or an explicitly imported ordinary file. Queue and provider also accept non-video project files without fragmenting them.

`TransferDatabase.open` takes an exclusive OS lock on an adjacent owner-lock file; another queue owner fails clearly. An in-process canonical-path guard supplements the OS lock. Crashes release the OS lock. Lock files may remain and contain no credentials. The directory must exist. `close()` is idempotent; await the queue before closing its database.

## Publication and verification

- Uploads hash the source and use bounded 256 KiB file buffers. Only a complete independently hashed copy is published.
- Publication writes data atomically by same-filesystem rename, then atomically publishes a small versioned JSON sidecar. Only valid sidecars are indexed. A restart repairs the data-published/sidecar-missing case by verifying the existing bytes. Original recordings are retained.
- The sidecar contains provider ID, logical key, byte count, SHA-256, creation time and caller metadata. It is ordinary JSON adjacent to an ordinary playable media file. No proprietary archive is required to retrieve media.
- Persistent partial files resume only when their saved expected size and SHA-256 match. All final bytes, including resumed prefixes, are independently hashed before success. A corrupt partial is discarded and reported for retry.
- Downloads reuse an existing local file only after size and SHA-256 verification. They never intentionally replace unrelated local files. An unconfirmed transfer is never marked complete.
- Upload identity is stable across restarts. Retrying a successful but ambiguously acknowledged upload compares existing metadata and actual file hash; it returns the existing remote reference instead of publishing a duplicate. A filename collision with different content fails clearly.

The folder provider's success means bytes were flushed and hashes matched at completion. Files can later be deleted or changed by other software. A network filesystem's actual power-loss durability depends on the filesystem/server. This is sharing, not a guarantee of permanent backup.

## Queue behavior

SQLite uses WAL, `synchronous=FULL`, a busy timeout, a versioned transaction for migration, and parameterized statements. Interrupted preparing/transferring/verifying jobs return to waiting on explicit startup recovery. Paused/cancelled jobs retain their state. Bytes already copied are recovered from validated partial files rather than invented progress.

Concurrency defaults to one and is bounded to three. Progress is emitted and persisted at most about five times per second plus final byte counts. EWMA speed uses observed byte/time differences and ETA is absent until a usable sample exists. Integrity hashing can take time after the byte counter reaches 100%; the state reads verifying during that work.

Retryable failures use bounded exponential backoff with a configured maximum attempt count. A provider-specified retry interval is always respected. Providers can mark a failure as network unavailable, producing waiting-for-network rather than waiting-for-provider. Unknown failures produce a generic safe error; account/session details and paths are not put in error text. Manually resume a failed job to retry it. The current queue runs foreground work, with no unsupported iPadOS background execution.

`pause`, `resume`, `cancel` and `suspend` commit their state before cancelling active I/O. Cancellation leaves recoverable temporary partials and never deletes the source. `suspend()` releases transfer pressure during recording/streaming; `start()` continues later. Real shared byte pacing and observed-policy hooks are implemented below. The queue does not manufacture congestion measurements.

## Security boundaries and limits

Remote keys reject traversal, absolute paths, Windows drive syntax, backslashes, control characters, reserved device names, and internal sidecar/temp names. Existing symlink components, data files, temporary paths and sidecars are rejected. Directory enumeration does not follow symlinks. Metadata sizes are bounded and versions validated. All filenames and manifests remain untrusted.

Dart's portable filesystem APIs do not provide descriptor-relative `openat`/`O_NOFOLLOW` or atomic no-replace rename on every target. These checks defend static malicious paths, not a hostile local process racing every filesystem operation. Select a folder whose local writers are trusted. Windows ACLs / iPad sandbox remain the process-level boundary. Per-key upload locks and per-destination download locks prevent simultaneous partial writes between cooperating clients; in-process guards supplement OS locks. Network filesystem lock semantics must be tested. Lock marker files remain after completion, contain no data or secrets, and are excluded from the remote index. UUID-based recording keys avoid ordinary collisions. Cross-process queue ownership is enforced only for processes using the same canonical database file.

## Upstream inspected and dependency pins

- sqlite3 **3.9.2**: [official example](https://github.com/simolus3/sqlite3.dart/blob/sqlite3-3.9.2/sqlite3/example/main.dart), `sqlite3.open`, parameterized `execute/select`, `Row`, `Database.close`; [package metadata](https://pub.dev/api/packages/sqlite3) inspected on 2026-12-02. Native assets use its upstream build hooks; target builds must validate them.
- crypto **3.0.8**: Dart-maintained SHA-256 streaming hash package.
- path **1.9.1**: portable host path handling; remote keys additionally validate Windows conventions on all hosts.
- test **1.32.0** (compatible with the pinned Flutter SDK): automated tests only.

No Telegram client is implemented in this package. A future TDLib provider must implement documented authentication outside the queue and report rate waits, confirmed remote identifiers and actual progress. Telegram distribution/compliance is a separate gate.

## Verification

On 2026-12-02, `dart analyze packages/storage` reported no issues and `cd packages/storage && dart test --compiler=source --concurrency=1 test` passed the provider/queue suite on Linux using Dart 3.14.0. The source compiler is required here so sqlite3 native build hooks run; the default kernel compiler omitted native assets. Source-compiler suites run serially because concurrent suite shutdown was observed to remove a sibling suite's temporary native asset library.

Automated tests cover real temp-folder copies, integrity, interrupted/resumed publication, deduplication after ambiguous completion, path rejection, symlinks, corrupted data/metadata, SQLite reopen recovery, owner locking, retry intervals, pause/cancel, downloads and bounded workers. These tests do not establish Windows SMB durability, iPad Files access/security-scoped bookmarks, or physical-device throughput. Record actual executed results in the main implementation status; source tests alone are not verification evidence.

## Remote recording index

`await RemoteRecordingIndex(provider).scan(maximumFiles: 10000)` reconstructs logical recordings from versioned recording/segment metadata in sidecars. The result contains `recordings`, `issues`, and `truncated`; the explicit file limit avoids unbounded channel/folder history scans. Ordinary imported files remain usable files and are not mistaken for recordings. The helper does not change the local database or choose a workspace. The application assigns results to the workspace whose explicitly configured provider was scanned; remote workspace IDs are ignored.

Metadata is validated for supported schema, identifiers, labels, timezone-bearing timestamps, supported numeric ranges, safe segment basenames, byte count and SHA-256 agreement with the file reference. Conflicting identities and overlapping offsets are quarantined. Identical duplicate segments are deduplicated deterministically. Missing sequence numbers or discontinuous offsets set `hasGaps`; applications must not present blind concatenation of these segments as a continuous recording. An unfinished latest segment is absent until publication; an index cannot promise the recording is complete solely from available files.

A corrupt folder sidecar emits a provider stream error and enumeration continues. The helper records handled errors in `issues` so a corrupt file does not hide other recordings. Callers using `list()` directly must handle its stream errors. Inspection of metadata is not a substitute for downloading and independently validating the actual media before export.

The application currently keeps provider IDs equal to workspace IDs. Therefore changing/removing the destination of a workspace containing recordings or noncancelled transfer history is prohibited; create a new workspace for another destination. This prevents paused, failed, completed or asynchronously finalising media from being rebound to an unexpected folder. Name and automatic-sharing preference changes remain allowed. This is a deliberate initial-release restriction; immutable destination revision IDs would allow more flexible future migration.

Verification update, 2026-12-02: all **61** storage tests passed with `dart test --compiler=source --concurrency=1 test`: twelve local-folder, six native adapter contract, eight final-manifest, ten policy/completion, twelve remote-index and thirteen queue tests; storage analyzer clean. The app controller's **16** destination-protection Flutter tests also passed. These checks do not verify target-device folder access or the full two-user workflow.

`LocalFolderProvider` treats a sidecar's writer provider ID as origin metadata and returns references bound to the current explicitly selected provider. Two participants may therefore use independent local workspace/provider IDs while reading the same shared folder. The remote workspace ID never chooses a local workspace.

Use `RemoteRecordingIndex.parseFile(remoteFile, providerId: job.providerId)` to repeat the same single-file metadata validation when completed downloads enter the local library. It returns a `RemoteRecording` with exactly one validated `RemoteSegment`; unsupported or inconsistent recording metadata throws `FormatException`.

For library selections, pass `expectedFile: segment.remoteFile` to `enqueueDownload`. This snapshot is persisted in job metadata. The queue compares the currently available reference before copying, then compares the provider's confirmed result before marking success. Key, provider, byte count, SHA-256, creation time and full metadata must match; canonical JSON comparison ignores object-key order. Changed selections fail clearly instead of silently substituting another file. A file already downloaded before a detected mutation is retained for review and is not reported complete.


## Authoritative completion and missing files

A contiguous prefix does not prove that all recording parts have arrived. `RecordingFinalManifest` stores the definitive expected segment identifiers, sequence numbers, SHA-256 digests, byte counts, capture offsets, final end offset, capture completion and versioned recording metadata. Creator/device IDs are preserved when present; older absent IDs remain null and are never inferred from names. Manifest generation requires an absolute JSON path, rejects symbolic links and unrelated existing files, and never replaces original media. The ordinary JSON manifest is uploaded under `recording-id/Recording Manifest.json`, with the same versioned metadata in its index sidecar.

```dart
final publication = RecordingFinalManifest(
  recording: recording.toJson(),
  expectedSegments: segments.map((s) => ExpectedRemoteSegment.fromJson(s.toJson())).toList(),
  captureComplete: true,
  finalEndOffsetUs: segments.last.endOffsetUs,
);
await publication.enqueueUpload(
  queue: queue,
  providerId: provider.id,
  localFile: File(appOwnedFinalManifestPath),
);
```

Call this only after the native engine supplies its definitive final count. The manifest is immutable at a given key. It can arrive before some media parts; the index compares every expected part before claiming completeness. `RemoteRecording.isComplete` is true only with a valid authoritative manifest, completed capture, all expected files and consistent continuous offsets. `captureComplete`, `expectedSegmentCount`, `missingSegmentSequences` and `finalEndOffsetUs` explain the state. Deleted last parts are detected even when the remaining prefix is contiguous. Missing final manifests return completion to unknown. A manifest whose media files are all missing remains visible with missing-part information.

`RemoteIndexResult.destinationAvailable == false` means the folder cannot currently be checked. The app should retain prior known index data, label it unavailable and retry later; it must not interpret disconnected storage as a mass deletion. Ordinary file availability and integrity are revalidated when transferring. No third-party sharing destination is advertised as permanent backup.

## Awaiting downloads for editing

`queue.awaitCompleted(jobIds, cancellation: token, timeout: optionalDuration)` waits for exactly the selected stable jobs. Completed jobs resolve immediately, paused jobs remain pending, and failed/cancelled jobs produce `TransferWaitFailure`. A timeout stops waiting and leaves the jobs recoverable. `cancelTransfersOnCancel: true` cancels only those selected jobs when the user's cancellation token fires; it never deletes media. The editing coordinator can therefore enqueue missing footage, await it, validate and ingest the files, then export. It should never mark editing preparation finished while required downloads remain pending.

## Foreground, network and recording priority

- `setForeground(false)` stops new work and cancels active I/O into a recoverable waiting state; `setForeground(true)` resumes an already started queue. Wire this to actual app lifecycle events. No unsupported background mode is requested.
- `setNetworkAvailable(false)` records waiting-for-network for active/new jobs. Set it from real connectivity evidence. Restoration resumes jobs without erasing confirmed partial data.
- `setBandwidthLimit(bytesPerSecond)` caps aggregate app-level copy throughput. A shared monotonic reservation limiter prevents worker concurrency from multiplying the cap. Changing limits resets reservations and safely restarts native operations with their new rate.
- `setNetworkPolicy(streaming: true)` conservatively gives the stream all transfer priority unless an explicit background byte budget is provided. `congested: true` pauses transfers regardless of that budget. Measured engine/network health must supply the congestion signal; this API does not pretend to measure it.
- Queue concurrency is one by default, bounded to three. `maximumPendingJobs` defaults to 512, includes paused/retryable jobs, and is enforced when adding new jobs. Worker queries are bounded to the pending-job limit rather than scanning the entire completed history. Transfer history and original recordings remain retained.

These are app-level byte budgets. Network filesystems, iCloud and other Files providers can buffer or synchronize independently, so app copy pacing is not a guaranteed cap on their underlying network traffic. Conservatively pause Files copies during streaming where a guaranteed network budget is required.

## Native Apple folder adapter

`NativeFolderProvider` uses `NativeFolderOperations(invoke:, events:)` supplied by the Flutter native bridge. External folder paths never enter Dart. The provider takes an opaque bookmark ID, local provider ID and app-owned temporary directory. It calls the agreed `folderList`, `folderStat`, `folderReadMetadata`, `folderUpload`, `folderDownload` and `folderCancel` methods documented in [IPADOS_FOLDERS.md](IPADOS_FOLDERS.md).

The adapter publishes the normal media file first and the ordinary index sidecar second, uses stable UUID copy-operation identities for native resume journals, verifies native SHA-256/coordinated-destination confirmation, forwards actual byte events and cancellation, and passes byte pacing to native chunk copies. Metadata copies are bounded to 256 KiB. Enumeration is nonrecursive per native operation and the Dart traversal limits entries and depth. Repeated native-copy confirmation means a verified coordinated destination copy, not proof that an independent File Provider finished remote cloud replication.

The six adapter tests use a clearly identified test-only channel host with real temporary file bytes. They cover publication, interruption before sidecar, stable operation IDs, independent participant identities, cancellation, rate propagation, untrusted keys and unavailable bookmarks. They do not compile or verify Foundation security scopes, File Provider behavior or physical Apple hardware. Those target checks remain in the hardware verification ledger.

## Telegram distribution gate

Official [Telegram API terms](https://core.telegram.org/api/terms) were fetched again on 2026-12-02. Clauses 1.3 (basic Telegram client functionality) and 3.3 (sponsored-message support when accessing channels), as well as application-specific API credentials and consent requirements, remain unresolved for a restricted media-sharing client. A narrow TDLib authentication adapter alone would not establish compliance. No Telegram storage provider is enabled or falsely presented as usable. Complete the client/compliance design and obtain legitimate app credentials before enabling that optional integration; do not bypass service restrictions.

## Last-known shared library snapshots

`RemoteIndexSnapshot.fromResult(result, providerId: id, observedUtc: utcNow).toJson()` creates a serializable observation for local SQLite settings. `RemoteIndexSnapshot.fromJson(json, providerId: id)` restores `recordings`, `observedUtc`, `truncated` and `hasIndexIssues`. `lastKnownOnly` is always true. `ageAt(nowUtc)` exposes the observation age; a negative duration reveals clock rollback instead of pretending the cache was just verified.

A snapshot stores relative remote file references and the original versioned final-manifest evidence exposed by `RemoteIndexResult.finalManifests`. It adds no local recording path, external Files bookmark path, credential, provider session or backend requirement. The pure `RemoteRecordingIndex.parseFiles` reconstruction uses the same grouping, integrity metadata, identity, gap and completion validation as live scans, with `destinationAvailable: false` because no provider was contacted. Restore never creates new delivery/integrity confirmation or promises that a remote file still exists. Existing completeness describes the historical observation. Actual downloads must still pin the expected reference and revalidate it against the configured provider.

Serialization is bounded to 10,000 file references, 16 MiB encoded JSON, depth 32 and 250,000 JSON nodes; individual file references also respect the 256 KiB sidecar bound. Unsupported schemas, wrong provider IDs, invalid dates, path traversal, corrupted digests, inconsistent final manifests and incomplete/colliding entries invalidate the snapshot clearly. An unavailable live destination, including one disconnected after the initial availability check but during listing, cannot be converted into a fresh empty observation. The app retains the prior valid cache and labels it last known until a successful scan. An intentional permitted destination change must clear the old workspace cache before showing the replacement destination.

Restored lists and nested metadata are immutable, and `toJson()` returns an owned copy. A caller cannot rewrite the evidence by editing its serialized result. Ordinary imported project files are not cached as recordings. Eleven snapshot tests passed, including disconnection during listing; twenty related live-index/final-manifest tests also passed after the pure-validator refactor; the storage analyzer is clean. Tests cover offline restoration, observation age, absent final parts, corruption/bounds, independent participant mapping, completion-forgery rejection and immutable snapshots. No storage/network call occurs during restoration.

## Shared finished videos and project files

`RemoteIndexResult.sharedFiles` contains validated ordinary file references separately from recording groups. New uploads use metadata `schemaVersion: 1`, `kind: sharedFile`, a portable `displayName`, optional stable creator UUID and display name. Existing `shared-files/` uploads without that metadata remain discoverable. Recording segments and final manifests are excluded from this list even when their key has that legacy prefix. `RemoteRecordingIndex.parseSharedFile` validates the same envelope and file metadata after download.

Projects are not sent through a video decoder or arbitrarily fragmented. Downloading uses the same persistent queue, pinned `expectedFile`, byte count and SHA-256 checks as recordings. A file's extension does not establish playability; empty ordinary files remain byte-exact files rather than being advertised as playable recordings. Shared files use normal filenames/containers and remain usable through the underlying folder without this application.

Snapshots retain these references in their existing bounded file list and expose `RemoteIndexSnapshot.sharedFiles` as immutable, last-known data. Restoration does not prove that a file remains remote. Seven shared-file tests passed, including real project-byte retrieval, legacy discovery, separation from recordings/final manifests, mixed cache restoration, malicious key/metadata rejection and empty-file integrity.

For partial scans, a conservative app retains its prior persisted snapshot when `issues` is nonempty or `truncated` is true, shows the independently validated live subset with a warning, and replaces the cache only after a clean full scan. Do not merge stale parts into a live recording and then claim fresh completeness. `destinationAvailable: false` always retains the previous observation.

Resource-pressure suspension preserves explicit user choices and existing retry schedules. `suspend()` always requests active I/O cancellation but changes only actively preparing/copying/verifying jobs into waiting; already paused, cancelled, terminal or provider/network-waiting jobs keep their state. Two real-folder race tests pace an active copy, pause/cancel it, immediately apply pressure/shutdown and recover SQLite, verifying that neither choice is revived and the original file is retained. The policy/queue suites passed all 25 tests after this correction. On 2026-12-03, the complete storage aggregate passed all 83 tests using the source compiler with concurrency one. Project-wide checks record their aggregate evidence separately.

Optional recording creator and device identities now use the same UUID syntax as the domain/database models. Missing legacy identities remain null. Invalid identities are isolated at indexing rather than reaching participant creation or media import. The recording-index and final-manifest suites passed 22 tests after this validation change.

Application integration evidence on 2026-12-03: five ordinary-file tests passed through complete application initialization, real SQLite and different sender/receiver workspace IDs. Manual project sharing works with automatic sharing off, zero-byte text confirms completion, Windows-incompatible source names normalize without modifying originals, legacy artifacts download, and validated cached local files are reused while the sharing folder is unavailable. FFmpeg/ffprobe paths deliberately point to nonexistent executables, proving these project-file operations never depend on media decoding. The application stores clean shared-index snapshots, preserves them offline and registers only explicit valid creator/device UUIDs without overwriting existing local identity ownership.

## Recoverable queue startup

Use `await openRecoverableTransferDatabase(path)` when opening the persistent queue. Its `RecoverableTransferDatabaseResult` exposes `database`, `recovered` and `recoveryBackupPath`. The normal queue ownership lock is acquired before any snapshot or move, stays held through recovery and belongs to the returned database until `close()`. Another application instance cannot reset or snapshot an owned queue.

Only SQLite's actual primary `CORRUPT` (11) and `NOTADB` (26) errors authorize a replacement. Existing database, WAL, shared-memory and rollback-journal files are copied before SQLite opens them; SQLite may otherwise checkpoint or remove journals while closing a failed connection. On confirmed corruption, those exact copies and surviving post-failure originals are preserved in a UUID quarantine alongside a `Recovery.json` explanation. The helper creates a fresh empty queue without touching any recording or provider file. Safety copies remain preserved if any subsequent quarantine/reopen operation fails.

`recovered: true` means a fresh queue was opened, not that lost jobs were restored or uploads were confirmed. The application may reconstruct recording uploads from its independently validated recording outbox; unrelated imports, paused selections and pending downloads require re-selection or manual metadata recovery. The quarantine is retained for that purpose. An optional `recoveryBackupPath` with `recovered: false` means a healthy transient snapshot could not be cleaned up.

Busy/locked databases, permissions/I/O failures, unsupported future schemas, invalid application metadata and symbolic links propagate without authorizing a reset. Future schema detection precedes journal-mode changes. A missing main database with remaining journals is preserved and refused rather than replaced. Snapshotting requires temporary disk space comparable to the queue metadata, never the recording media. Native Files bookmarks and sharing credentials are not opened by this operation.

Ten startup recovery tests use actual SQLite corruption, on-disk journals, a separate process holding the owner lock, SQLite contention, unsupported schemas, denied filesystem permissions and symbolic links. They verify exact preservation and that a returned database retains exclusive ownership. These host tests establish queue recovery behavior; they do not establish physical recording or remote-provider reliability.

Verification on 2026-12-03 after startup recovery integration: the complete storage aggregate passed **93 tests**, and `dart analyze` reported no issues. Command: `dart test --compiler=source --concurrency=1 test`. Source compiler/concurrency one are required for this host's SQLite native-asset test setup. App-level startup integration is tracked separately.

Controller startup integration on 2026-12-03 passed three Flutter tests with a real generated H.264/AAC fixture, SQLite and local folder. An authoritative final local manifest is written even with automatic sharing off. A damaged metadata index is reconstructed with complete count/timestamps while destination and sharing consent remain unset; damaged queue metadata is quarantined while healthy recording metadata and media remain unchanged. A future metadata schema leaves file bytes intact, releases the queue owner after initialization fails and permits successful retry on the same controller after a supported schema is restored. No remote file was published in these consent-off recovery tests. Test file: `apps/studio/test/startup_recovery_integration_test.dart`.

## Authentication waits and provider-ready events

A provider reports `ProviderFailure(requiresAuthentication: true)` when continuing requires account sign-in, independently of its timed-retry flag. The queue atomically stores `waitingForProvider` with `nextAttemptUtc: null` and resets transient failure attempts using existing SQLite columns. This state has no retry timer, survives restart and is unaffected by foreground/network-policy toggles. It does not exhaust six retries while the user is signing in.

Call `queue.providerAvailable(providerId)` only after a genuine provider/account-ready event, including initialization with an already restored ready account. It wakes only that provider's event-driven waits. Paused/cancelled/failed/completed jobs and unrelated providers remain unchanged; ordinary rate limits/backoff retain their actual deadlines and attempt counts. An in-memory ready-event generation also retains an event racing an outstanding late authentication error, preventing a newly authenticated job from becoming stranded. The event changes neither sharing consent nor destination.

Three SQLite/real-folder integration tests cover timer-free restart persistence, attempt-budget preservation, explicit pause/cancel and provider isolation, unchanged ordinary backoff and late-error/ready-event ordering. Telegram independently maps actual 401/session-expiry responses to this flag and tests ready-event resumption through real SQLite and the test-only TDLib protocol host.

Post-reconnect verification on 2026-12-03: the complete storage suite passed **96 tests**, the Telegram suite passed **29 tests**, and both package analyzers reported no issues. No schema migration was added; event-driven account waits use the existing status, retry-time and attempt columns.
