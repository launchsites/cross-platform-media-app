# Native iPad editing export

`NativeEditingExporter.swift` implements editing preparation with AVFoundation, AVFAudio, Core Media and CryptoKit. It **has not been compiled with Xcode or run on a physical Apple device in this Linux environment**. Source integration and device verification remain separate acceptance gates.

## Bridge contract

The shared app invokes `prepareEditingExport` with:

```
{
  operationId: UUID,
  exportId: UUID,
  recordings: [{
    id: UUID,
    creatorDisplayName: String,
    startUtc: ISO8601 UTC string,
    manualOffsetSeconds: Double,
    timingUncertaintySeconds: Double?,
    applyMeasuredClockDrift: Bool = true,
    clockDriftAnchorSeconds: Double = 0,
    measuredClockDriftPpm: Double?,
    clockDriftConfidence: Double?,
    driftMeasurementIntervalSeconds: Double?,
    audioTrackNames: {"0": String},
    segments: [{path: String, sequence: Int, closed: true}]
  }]
}
```

The native class accepts both `prepare(arguments:) async throws` and `prepare(arguments:completion:)`. Construction is `NativeEditingExporter(rootDirectory: optionalURL, event: callback)`; the default root is app Documents/Exports. `cancel(operationId:) -> Bool` cancels the active export session or reader. The plugin owns the shared foreground/idle lease and channel result delivery. Only one native editing operation runs at a time. UUIDs are normalized to lowercase.

The result is `{directory, manifest, batchDirectory?}`. A standalone export uses `Documents/Exports/<folderName>-<exportIdPrefix8>`, with a friendly default label. Optional `batchId`, `batchName`, `sessionName` produce `Documents/Exports/<batchName>-<batchIdPrefix8>/Session01` (Session01–Session99), allowing the shared app to cluster unrelated time groups into distinct sessions in one date folder. Labels are limited to 120 UTF-8 bytes and reject controls, traversal and path characters. A failed/cancelled session never removes previously completed sessions. Each exporter call still accepts only one connected overlap group. The plugin can present this directory through the Files/Share Sheet flow. Progress events have `type: exportProgress`, `operationId`, optional `recordingId`, `phase`, actual `progress` within that phase, and `progressScope: phase`. Events also include actual `completedRecordings`, `totalRecordings`, and zero-based `currentRecordingIndex`; recording completion increments only after its outputs are validated. AVAssetExportSession supplies video progress; audio uses actual sample frames written. Hashing and loading can legitimately remain in one phase until complete; no invented whole-job percentage is reported.

## Processing behavior

All source files must be closed, regular files beneath app Documents or Application Support. `SandboxMediaValidator.safeURL` rejects traversal and symlinks. Each segment is structurally validated as H.264/AAC. Each audio track must intersect the actual video range and produce at least one real compressed packet, preventing header-only tracks from generating empty editing files. Segments are hashed in bounded chunks, and checked for size/modification changes while loading. Segments must have contiguous zero-based sequences and identical video/audio format descriptions. Audio track-count or format changes fail clearly. Limits are 32 recordings, 4096 segments per recording, eight audio tracks, and at most one day per logical recording. These are processing safety limits, not evidence of tested long-session performance.

For each segment the primary video's actual presentation time range establishes its timeline origin and duration. The matching intersection of every audio track is placed relative to that same origin; audio is never independently shifted to the beginning. Compositions reconstruct segments without re-encoding where passthrough supports them. Only recordings connected by actual UTC overlap can share an export. Capture UTC plus the supplied manual adjustment determines the common origin. Clock uncertainty stays unknown when no measurement exists.

Later-starting recordings receive frame-rounded leading black video. AVVideoComposition renders an explicit black instruction followed by transformed gameplay at the source nominal cadence. This operation uses the system highest-quality export preset and necessarily re-encodes video; subsequent validation requires H.264 and fails if the device produces an unsupported codec; the manifest discloses re-encoding/cadence normalization and offset rounding. Original audio tracks are then added separately by passthrough remux, avoiding an accidental mixdown of independent editing tracks. The output's codec, track count and duration are validated before publication. First-frame rendering and independent AAC track behavior still require target tests.

Every actual audio track also produces a PCM signed 16-bit WAV. AVAssetReader decodes only that composition track; sample timestamps explicitly determine where decoded frames belong. The writer inserts actual PCM silence for gaps, trims timestamp overlap/preroll, clips to the common video duration, and writes a precise target sample count. It verifies decoder format and the completed WAV's sample count. The manifest includes sample rate, channel count, sample frames, inserted silence, trimmed overlap and SHA-256. This is decoded PCM extraction with possible 16-bit quantization, not a promise of lossless AAC bitstream conversion. Mono/stereo at 8–96 kHz are supported. WAV's ordinary 4 GB size limit is enforced; files exceeding it require a shorter export, rather than producing an incompatible fragment or empty track.

Exports are built in a managed temporary sibling folder and renamed only after all media and the JSON manifest are complete. Existing exports are never overwritten. Cancellation removes only this operation's temporary products. Original recordings are never modified or deleted. Unexpected process termination leaves owned `.editing-export-*` staging folders and an app-private recovery journal. Validated recordings are checkpointed and reused on a matching request; unfinished codec work restarts. Safe recovery and cleanup are described below. Free-space preflight includes a conservative media/PCM reserve, although changing free storage can still cause an operation to fail safely.

## Required verification

- Compile against the pinned Flutter/iPadOS plugin with supported Xcode.
- Use native synthetic assets with known frame numbers, nonzero video/audio start PTS, and rational rates such as 59.94 FPS.
- Verify missing/duplicate frames and audio continuity across every reconstructed boundary, including AAC encoder priming.
- Confirm the leading black interval, orientation, exact video frame cadence and per-track PCM placement.
- Confirm multiple independent AAC tracks survive passthrough remux and ordinary playback selects the intended default track.
- Cancel during hashing, native rendering, WAV decoding and final publication; preserve all original files.
- Exercise low storage, malformed metadata, source replacement, app interruption and stale staging.
- Verify Files/Share Sheet behavior, physical A16 iPad thermal/memory use and two-hour workloads.
- Import actual output into CapCut and Premiere Pro before claiming editor compatibility.

Structural AVFoundation validation is not a full decode of all video frames. The shared waveform estimator supplies common-audio anchors and bounded linear drift observations. The native exporter applies eligible correction to video and audio together, while a user override can retain manual/clock timing. Nonlinear drift remains unverified. Native timing precision must be measured on an Apple target before it is advertised as verified.

## Upstream API review

Reviewed Apple's current declarations and documentation for [composition insertion](https://developer.apple.com/documentation/avfoundation/avmutablecompositiontrack/inserttimerange(_:of:at:)), [AVAssetExportSession](https://developer.apple.com/documentation/avfoundation/avassetexportsession), [AVAudioFile](https://developer.apple.com/documentation/avfaudio/avaudiofile), [AVAssetReaderAudioMixOutput](https://developer.apple.com/documentation/avfoundation/avassetreaderaudiomixoutput/init(audiotracks:audiosettings:)), [format equality](https://developer.apple.com/documentation/coremedia/cmformatdescriptionequal(_:otherformatdescription:)), [bounded sample-data copying](https://developer.apple.com/documentation/coremedia/cmblockbuffercopydatabytes(_:atoffset:datalength:destination:)), and [video layer instructions/background fill](https://developer.apple.com/documentation/avfoundation/avmutablevideocompositioninstruction/layerinstructions). APIs retain the iPadOS 17 deployment floor; newer async export APIs were not assumed available.

## Native clock correction and recovery

`applyMeasuredClockDrift` defaults true, but correction requires finite measured ppm within ±500, confidence at least 0.8 and a measurement interval of at least 60 seconds. `clockDriftAnchorSeconds` is candidate-local media time at the common-audio match used for constant alignment. For slope `s=ppm/1000000`, duration scale is `F=1/(1-s)` and effective epoch shift is `(1-F)*anchor`. Both the common origin and every track use this mapping. AVMutableComposition scales the content range across all tracks before inserting the common leading interval. Video is rendered when retiming is needed. AudioMixOutput uses Apple's documented `.varispeed` algorithm, writing exact-target-count PCM; each corrected WAV is then encoded independently through the Apple M4A preset before the AAC tracks are remuxed with the rendered video. Generated internal WAV/M4A assets still prohibit all external references. The manifest discloses actual video/audio re-encoding, rate scaling and epoch changes. This source has not been run against an Apple SDK or physical device.

`NativeExportRecovery.swift` maintains app-private `Application Support/EditingRecovery` journals and Darwin `flock` leases. The request fingerprint includes real input hashes, target and timing settings. Ownership nonces bind registered staging folders; per-recording checkpoints contain output filenames, sizes and SHA-256. A stable `exportId` resumes a matching request, revalidates completed outputs and restarts only unfinished recordings/codecs. Published receipts recover a crash between the folder rename and the Flutter database update. Unknown files, symlinks, active leases, missing originals and hash mismatches block unsafe cleanup. Completed export directories are never cleanup targets.

Plugin methods `recoverEditingExports` and `discardEditingExport` call native `recoverInterruptedExports(arguments:)` and `discardInterruptedExport(arguments:)`. Both take a cancellable `operationId`; recovery optionally takes `cleanupStaleAfterSeconds` (default seven days), and discard requires an `exportId`. Recovery returns pending/published entries, cleaned IDs and issues. Each entry contains the export ID, destination, recording IDs, completed/total recording counts, update UTC and published state. Hashing checks cancellation each 1 MB chunk and cleanup checks before each deletion. Capture/streaming signal cancellation and proceed; a new export waits for the recovery task to release its lease.

Desktop tests prove the common arithmetic, actual media correction and durable process-kill recovery. Native code currently has grammar/API-source review only. The Apple hardware checklist must explicitly exercise scaled composition edits, varispeed WAV timing, independently encoded AAC tracks, suspension/process death, source loss, stale cleanup and multiple app scenes before native recovery/retiming are marked verified.

Additional upstream review: [scaling all composition tracks](https://developer.apple.com/documentation/avfoundation/avmutablecomposition/scaletimerange(_:toduration:)), [audio mix output time-pitch selection](https://developer.apple.com/documentation/avfoundation/avassetreaderaudiomixoutput/audiotimepitchalgorithm), [varispeed](https://developer.apple.com/documentation/avfoundation/avaudiotimepitchalgorithm/varispeed), and [Apple M4A export preset](https://developer.apple.com/documentation/avfoundation/avassetexportpresetapplem4a).
