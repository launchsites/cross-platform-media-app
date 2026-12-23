# Personal-account Telegram sharing

`studio_telegram` is a production TDLib JSON client/provider implementation. It loads the actual native TDLib library; it has no production simulated transport. Native Windows/iPad builds, real application API credentials and account/hardware validation are still required to qualify a release. Additional storage services are outside this package.

## Application integration

```dart
final transport = await NativeTdJsonTransport.open();
final account = await TelegramAccount.open(
  transport: transport,
  configuration: TelegramConfiguration(
    apiId: applicationApiId,
    apiHash: applicationApiHash,
    sessionDirectory: appPrivateTelegramDirectory,
    deviceModel: deviceModel,
    applicationVersion: appVersion,
  ),
  secrets: platformSecretStore,
);
```

`TelegramSecretStore` has asynchronous `read`, `write` and `remove` string methods. Implement it with Apple Keychain or Windows user-scoped DPAPI. A random 32-byte database encryption key is stored there and passed as TDLib's base64 `database_encryption_key`; it is never written to plaintext settings. Existing encrypted sessions with a missing key fail and remain preserved. The account holds an OS/in-process session owner lock for its lifetime. Use an app-owned session directory, excluded from media sharing and diagnostics. Downloaded/generated TDLib file cache is separate from original recording files and may consume local storage.

Application API ID/hash are application configuration from a legitimate app registration. Distribution supplies these once; ordinary users should only see account sign-in. No personal credential, API hash, verification code or session belongs in Git. The implementation does not ask users to create extra accounts, use the Bot API, or bypass limits.

Listen to `account.authorizationChanges` and read `account.authorization`. Submit only the value requested by the current TDLib state using `submitPhoneNumber`, `submitCode`, `submitPassword`, `submitEmailAddress`, `submitEmailCode`, `resendCode`, `requestQr`, explicit terms-accepted `register`, or password-recovery methods. QR confirmation, registration terms and premium-required/unsupported states remain explicit. No in-app purchase API or eligibility bypass is invented. `setForeground(bool)` sets TDLib's documented online presence option; it adds no background execution entitlement. `close()` flushes/closes native databases and retains the login; `logOut()` is an explicit account action. `close()` is idempotent and all callers await the same teardown.

`listPrivateDestinations()` returns existing private channels and actual posting rights. `privateDestination(chatId)` revalidates membership, private visibility and content-saving restrictions. A selected destination is an account-specific numeric chat ID, not a title match. Channels made public, left/revoked channels and protected-content destinations are rejected instead of silently substituted. Account updates and requests are correlated with `@extra`; raw TDLib errors are sanitized, error 406 text is never processed, and flood waits preserve the provider retry interval.

```dart
final provider = TelegramStorageProvider(
  id: localWorkspaceId,
  account: account,
  chatId: explicitlySelectedPrivateChannelId,
  workDirectory: appOwnedTransferWorkDirectory,
);
final queue = TransferQueue(
  database: persistentTransferDatabase,
  providers: {provider.id: provider},
);
```

The provider implements the existing `StorageProvider` interface. Recording logic remains provider-neutral. The app must bind workspace destination and explicit automatic-sharing consent before enqueueing files. Account configuration alone never uploads anything. Provider constructors have no subscriptions or background work. Each operation rechecks the current selected destination and posting permission.

## Ordinary media and remote reconstruction

By default, uploads preserve the original bytes in normal document messages (`inputMessageDocument`, content-type detection disabled). New explicit shares with verified local video proof can use the video presentation described below. A standard independently playable MP4 stays a normal MP4, and project files stay whole ordinary files. No recompression, encrypted archive fragments, proprietary media container or arbitrary project-file splitting is used. Human-readable names/captions include creator/source/time/part where available. Machine identity markers are stable versioned protocol fields, independent of the application's display branding.

A second ordinary JSON document contains the versioned `RemoteFile` envelope, SHA-256, relative key, metadata and confirmed channel message/file identity. This readable index is not required to retrieve/play the media in an official client. `list`/`metadata` rebuild the index only from the explicitly selected channel's history and validate its referenced original message. Different participants remap references to their own local workspace/provider IDs. Deleted originals do not remain available merely because their JSON document survives. Malformed/cross-channel/conflicting metadata is excluded with an error while valid entries remain visible.

New index filenames use a short alphanumeric stem to avoid native filename shortening. For older indexes, only exact full-token or known 47/48-character truncated names with the original or observed normalized separators are candidates. The complete caption token, envelope and referenced media remain authoritative; a shortened filename never substitutes for any integrity or destination check.

If a legacy v1 message passes the association checks but its file has a different unique ID, the provider can try one bounded server search around the exact message ID. It checks up to two results for exactly one matching channel message and still requires the saved unique ID, original caption, byte size, and permission to save the media. Each scan makes up to eight such requests, with a five-second limit per request. A fresh server search may still return TDLib's existing local file identity. The provider excludes the entry if the saved identity remains unconfirmed.

Pinned TDLib source shows that ordinary message lookup can use local state and a nonempty search query uses the server. [Message lookup](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/td/telegram/MessagesManager.cpp#L14597-L14623) · [Channel search](https://github.com/tdlib/td/blob/d18edaa2992e9caf2968d44b5fb8bec52ebd1e66/td/telegram/MessagesManager.cpp#L18365-L18413)

History is paged and bounded to 20,000 messages by default (configurable reviewed maximum 100,000). Reaching the bound fails clearly instead of calling an incomplete scan an empty/deleted library. Index documents are at most 256 KiB with bounded JSON depth/node count. All remote keys obey the cross-platform safe-key contract. Download cache paths must remain inside the configured TDLib files directory, without symbolic links. Final local downloads have an exclusive target owner, staging publication, byte-count and SHA-256 checks; existing unrelated files are never replaced. Original recordings are never deleted.

The maximum original file is 1,800,000,000 bytes, leaving margin below ordinary-account Telegram limits without relying on Premium or extra accounts. Oversized playable media uses the app's validated media segmentation; non-media projects remain unsplit and require a suitable destination/size. Empty documents are rejected explicitly because Telegram cannot send them.

## Real progress, resource policy and recovery

New explicit nonsplit Telegram shares can carry a private local video-presentation proof produced by the app's real media probe. This is not user-supplied or received index metadata: the reserved `localTelegramVideoPresentation` key remains only in the local outbox, is stripped before publication, and is rejected in incoming indexes. The provider checks its source SHA-256/length against freshly read bytes before any preliminary upload. Old jobs without this proof remain documents.

Qualifying media uses the pinned `fileTypeVideo` and `inputMessageVideo`/`inputVideo` constructors, actual positive integer duration/dimensions, no self-destruction/spoiler, and a streaming hint only for verified, front-loaded MP4 files without detected fragments. Originals are not re-encoded. Unsupported codec/container/track/display geometry keeps file-attachment presentation. The app restricts qualification to actual MP4/H.264, up to one AAC track for imports or eight for closed recording segments, and identity square-pixel uncropped geometry. A bounded conservative metadata guard also rejects possible `clap`/`cmov` signatures. Optional probing yields to capture/stream/export work and supports bounded timeout/shutdown cancellation. Structural native probing does not claim complete decoding or all-browser compatibility.

The same original-content token and delivery journal apply to both presentations. An already delivered document is never resent as a video to change its appearance; ambiguous old dispatches still withhold duplicates. Separate real-service consent, browser playback and original downloaded SHA evidence are necessary before calling this new path verified.

`inputFileGenerated` feeds bounded source chunks through the queue's `CancellationToken.checkpoint(bytes:)`. Generated bytes are hashed against the original digest before successful finalization. This supplies app-level byte pacing without changing the entire account network type. TDLib `updateFile` supplies actual uploaded/downloaded bytes. Downloads use TDLib's saved cache ranges for resume. Capped media and details reads request bounded ranges. Unrestricted media asks TDLib for the whole file in one request and waits for native progress updates. Native chunk/network buffering can still produce short bursts under a cap.

For unrestricted uploads Studio finishes writing and hashing TDLib’s local file before making bytes available to its uploader. This lets TDLib save confirmed remote parts alongside the complete local file. Retry uses the same generation identity. Cache eviction, changed paths, expired server state or an interruption before persistence can still require a restart. Paced uploads keep incremental generation to enforce the bandwidth budget and may restart the active part. Completed messages still reconcile separately.

The pinned `FileUploader::on_progress`/`FileManager::remote_size` implementation confirms a full preliminary payload through `uploaded_size` even though `is_uploading_completed` stays false until message delivery. The provider waits for the complete payload and verified generation before committing `sendMessage`. Bulk transfer cancellation therefore uses `cancelPreliminaryUploadFile`; it never requires a global account-network shutdown. A message already committed can still finish when the app pauses/cancels; its persistent delivery journal and channel history reconcile the result. The provider never uses `deleteMessages` to cancel: inspected native code can resolve a temporary ID to a delivered message and delete the raced channel post.

A job is complete only after TDLib confirms both original and JSON-index message delivery. Acknowledgements arriving before `sendMessage` returns are retained. Deterministic content tokens, exact file size/hash and confirmed message/file IDs reconcile interrupted publication without filename-only deduplication. Durable pre-dispatch journals preserve ambiguous sends across restarts. If TDLib cannot establish whether a dispatch was delivered, the provider reports that uncertainty and withholds duplicate dispatch. Confirmed failed native messages can use documented `resendMessages`. No remote storage service is a guaranteed permanent backup.

Native generation edge cases are handled: successful `finishFileGeneration` itself emits a stop update, and a previously completed generated file can be reused without any new generation-start update. Cached reuse requires size and SHA validation. Pause/cancel/lifecycle/resource policies remain governed by the persistent shared transfer queue; the app should close TDLib normally during shutdown and accept ordinary iPadOS suspension.

## Transparent channel content and terms

The implementation supports explicit selected-channel history/text actions, registration/update terms acceptance and actual Telegram sponsored-content APIs. Index scans never mark unrelated conversation messages as read. `channelMessages`, `sendChannelText` and visible-message reporting are explicit UI actions. There are no automatic invitations, channel creation, unrelated account actions, tracking or advertising supplied by this application.

`loadSponsoredMessages(chatId)` requests actual service content only when the user views that selected channel. It returns sanitized `TelegramSponsoredMessage` values; media must fully download before display. The app's `TelegramSponsoredSection` displays complete service text, attribution/media and Sponsored/Recommended labels, reports a view only after actual viewport visibility, and reports/opens links only for explicit taps. Empty service responses render nothing. This implements the reviewed channel-content obligations without inventing ads or weakening the user's original no-app-advertising preference. The current Telegram API terms were inspected; this private consensual-sharing implementation is not a public storage service or a restriction workaround. Maintain these obligations when updating the client.

## Native dependency and evidence

TDLib is pinned to **1.8.71**, revision `d18edaa2992e9caf2968d44b5fb8bec52ebd1e66`. The real FFI loader verifies both version and commit before creating a client, disables native file/stderr logging and fails with actionable guidance if the dependency is absent/incompatible. It polls native receive with timeout zero and bounds JSON buffers. See [native build/integration](../../docs/TDLIB_NATIVE.md), `scripts/build-tdlib.ps1` and `scripts/build-tdlib-apple.sh` for exact Windows/Apple source builds. No target native binary is fabricated or downloaded without source/provenance checks.

[upstream/td_api.selected.json](upstream/td_api.selected.json) records the exact upstream schema revision/SHA-256 and inspected request/constructor definitions. Tests validate production request fields recursively against that immutable schema. [upstream/TDLib-LICENSE.txt](upstream/TDLib-LICENSE.txt) retains the upstream Boost licence. Native build receipts include dependency notices and pinned OpenSSL/vcpkg provenance; release packaging must retain them.

Run `dart analyze` and `dart test --compiler=source --concurrency=1 test` from this package. Tests explicitly use a test-only JSON peer and a separately compiled test-only C ABI to exercise actual FFI/UTF-8 lifetime, authorization, persistent SQLite transfers, real temporary-file bytes, a genuine H.264/AAC MP4 round trip through the provider contract, flood waits, native generation ordering/cache reuse, source mutation, cancellation, integrity, privacy gates, deletion and ambiguous-delivery reconciliation. These are host/protocol tests, not evidence of successful Telegram authentication, service delivery, official-client playback or physical target behavior. Native builds, real credentials/account tests and Windows/iPad long-session performance remain unverified.

Verification on 2026-12-03: all **28 package tests passed**, with no skipped cases on this host, and package analysis reported no issues. Four Flutter sponsored-section visibility tests also passed. Windows TDLib script PowerShell parsing and Apple script Bash syntax passed; no target native build or real account/service result is claimed.

Authentication reconnect update: TDLib 401/session-expiry failures now report `ProviderFailure.requiresAuthentication`. The shared queue persists a timer-free provider wait and resets the transient failure budget; it cannot fail permanently just because sign-in takes longer than six timed attempts. The app invokes `queue.providerAvailable(workspaceProviderId)` on actual Telegram-ready transitions and initial ready-session restoration. This preserves pause/cancel, other providers and normal flood-wait deadlines. The package suite now contains **29 tests**, including a real SQLite authentication-wait/resume case through the test-only JSON host.
