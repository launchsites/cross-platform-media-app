# Architecture

## Scope and release boundary

Build a native Windows/iPadOS recorder around shared Flutter application logic. Reliability of local capture, closed-segment publication, durable sharing and editing exports precedes streaming and overlays. Linux is a development/test host only. A source implementation is not accepted as a working target-platform release until the hardware checklist and end-to-end workflow pass.

## Boundaries

```mermaid
flowchart TD
  UI[Flutter Studio / Library / Transfers / Settings] --> Core[Application and recording state]
  Core --> DB[SQLite metadata and preferences]
  Core --> Bridge[Native recording boundary]
  Bridge --> OBS[Windows: managed portable OBS]
  Bridge --> AV[iPadOS: AVFoundation / VideoToolbox]
  Core --> Queue[Persistent bounded transfer queue]
  Queue --> Local[Local-folder storage provider]
  Queue --> Telegram[Optional personal-account TDLib provider]
  Core --> Accounts[Official YouTube / Twitch account clients]
  Accounts --> Secure[Keychain / Windows DPAPI]
  Core --> Export[Validated editing export]
  Export --> FFmpeg[Windows FFmpeg process adapter]
  Export --> AVExport[iPadOS native export adapter]
```

No widgets contain media-processing commands. Engine state is recovered from the engine before controls become ready. Recording and streaming are independent; a UI or network failure must not terminate an otherwise healthy recording. Transfer workers consume immutable completed files, never the file currently being written.

The local metadata database tracks recordings, ordered segments, workspaces, preferences and export history. Workspace dates derive from the recording start in the configured IANA timezone, retaining one identity across midnight. Shared-folder metadata is reconstructed through RemoteRecordingIndex; the explicitly selected local provider determines the workspace, never an incoming workspace ID. Transfer persistence belongs to the storage package. Files are independent of database rows. Versioned manifests preserve participant/device identities and recording/segment metadata for implemented database reconstruction/import. Authoritative final manifests identify expected segment count and allow remote indexing to distinguish a finished recording from a contiguous prefix. Database metadata and media publication are separate durability domains: publication/recovery code must reconcile interrupted operations instead of assuming a cross-filesystem transaction.

## Significant decisions

1. **Flutter with native engines.** Shared state and navigation use Dart; AVFoundation stays in Swift and OBS is controlled through its documented v5 WebSocket protocol. There is no OBS port for iPadOS.
2. **Portable OBS isolation.** A pinned upstream Windows ZIP is provisioned into an application-managed directory. Existing user OBS profiles are not imported or changed. A pinned version is a candidate until target-machine validation passes; upgrades require a new evidence record.
3. **Fail closed on recording control security.** OBS authentication and local-machine control restrictions must be established before ordinary recording is enabled. Secure credential storage and managed configuration need target-platform validation. No unauthenticated network listener is an acceptable fallback.
4. **Native segmented Apple capture.** Capture runs continuously; encoded samples and AVAssetWriter segmentation are the research path. Independently playable MP4 publication and audio continuity need measured physical evidence. Do not advertise this as seamless merely because AVFoundation can produce fragments.
5. **Local-folder provider first.** A real filesystem provider exercises integrity, retries, persistence and publication without an account or mandatory backend. Cross-participant provider IDs are mapped onto the explicitly selected local folder. Download selections pin the full remote reference; changed metadata fails instead of replacing selected footage. Each completed download is independently validated and imported so one failed file does not prevent other jobs from progressing. A network share is only as available and durable as its mounted filesystem. Mobile sandbox access is a separate native integration requirement.
6. **Provider-neutral metadata.** Telegram messages are remote references, never recording IDs or the core index schema. Actual TDLib posts ordinary playable media and readable versioned index documents only to the explicitly bound private channel. Personal authentication, official channel content/sponsored responses, rate limits and confirmed delivery remain provider concerns. Native iPad Files bookmarks/coordinated transfers implement the same folder provider contract.
7. **Conservative export.** Video is copied only when streams and timestamps are compatible; desktop MP4 audio is encoded from an exact PCM timeline rather than naïvely concatenating AAC priming/padding. The desktop app stores manual timing adjustments per recording and remembers its export parent. Timeline plans retain unknown clock uncertainty. Later starts receive real black/silence padding, which requires encoding. Originals remain intact; iPad export uses a separate native AVFoundation path rather than a subprocess. Both paths preserve originals and expose timing confidence.
8. **No automatic footage deletion.** Cleanup may remove owned temporary artifacts after validation, never user recording originals. Remote deletion requires explicit user action and confirmation.
9. **Measured timing correction.** Actual capture timestamps and UTC anchors are recorded. Clock checks remain explicit/optional. Two reliable common-audio windows can enable bounded linear drift correction with a manual override; video retiming requires encoding and audio requires resampling. The anchor, correction ratio, confidence and processing are disclosed in the export manifest. Independent clocks, nonlinear drift or absent common audio prevent any promise of frame precision. Physical accuracy still requires measured evidence.
10. **GPL-2.0-or-later original code.** This supports an open project alongside OBS. Bundling a third-party binary still requires the correct notices, matching source and a review of that binary's dependency configuration.
11. **Account actions stay explicit.** Public-client PKCE runs through the system browser or native external authorization session. Official APIs manage permitted titles, existing broadcasts, read-only chat and counters; RTMP only carries media. Tokens, stream keys and secret-bearing browser-overlay addresses belong in native secure storage. Missing registration or account eligibility never blocks offline recording.
12. **Owned export checkpoints.** Private journals bind exports to exact input hashes, settings and destinations. Restart reuses completed validated recording outputs and redoes unfinished codec work; it does not resume an encoder at an arbitrary byte offset. Locks and ownership checks prevent another window or an unrelated folder from being adopted. Original footage is never removed by recovery.
13. **Native qualification is bound to its inputs.** Apple preparation/resolution precedes source hashing. Receipts bind generated account/native inputs, retained Swift locks and actual unsigned app files; SideStore verifies the copied bytes, while signed archive/export rechecks inputs and locks. Generated display/diagnostic/account version strings share the pubspec version source. Integrity fixtures and authored native test commands cannot replace real SDK compilation or hardware acceptance.

Windows clean recording and stream composition use separate OBS views/encoders when independent overlays are requested, with native binding proof before streaming. Text, image, video, browser, chat and counter layers are ordered and bounded; a failed stream-view setup stops streaming while preserving recording. Apple uses a separate bounded native stream compositor. Both native routes require actual SDK/hardware qualification. User-requested browser overlays may make external connections; service text is never evaluated as code.

## Failure and concurrency rules

- One recording transition at a time; reconcile after transport failures before retrying commands.
- Finalisation, validation and queue insertion are distinct steps. An incomplete file never becomes a shared recording.
- Stable transfer identity and provider reconciliation handle an uncertain delivery result before re-uploading. Workspace destinations cannot be rebound once recordings or noncancelled transfer history refer to them; a new destination needs a new workspace.
- Bounded transfer concurrency prevents background work from growing without limit. Recording and active livestream bandwidth take priority.
- Missing remembered devices require a user-visible replacement choice, not an implicit camera or microphone change.
- App interruption leaves closed segments and persistent jobs recoverable. iPadOS suspension is not treated as a background transfer entitlement.

## Plan and acceptance gates

1. Establish contracts, state models, migrations and highest-risk native experiments.
2. Connect the shared interface to honest platform capabilities and durable settings.
3. Validate managed Windows local capture, tracks, splitting and restart recovery.
4. Validate iPad capture, HDMI audio, segment continuity, storage and interruptions.
5. Validate local-folder sharing and persistent transfer recovery, then optionally a compliant remote provider.
6. Complete library indexing, playback, download reuse and file sharing.
7. Complete timeline alignment and exports; test actual CapCut and Premiere versions.
8. Add independently controlled streaming, then basic overlays.
9. Package and sign; pass two-hour physical sessions, fault injection, accessibility and two-user acceptance.

The detailed source/test/blocker ledger is [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md).
