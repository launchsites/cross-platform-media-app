# Native continuous-segment integration fixture

`engines/ipados/Tests/CaptureCoreTests/SegmentBoundaryIntegrationTests.swift` is a real AVFoundation codec/writer/MP4/remux/decoder XCTest source. **It has not compiled or run here.** The available environment has no Apple Swift compiler, SDK, Xcode, iPad or simulator. A Swift syntax grammar check is not an SDK build or a passing test. Every tolerance below is a proposed acceptance criterion, not an achieved measurement.

## What the test actually constructs

The test builds 180 real CVPixelBuffers in 32BGRA at 320×180, 30 FPS for six seconds. Each frame contains an eight-bit frame-index barcode and its inverse in large grayscale blocks. It builds 288,000 mono signed-int16 PCM samples at 48 kHz from a deterministic continuous three-tone signal (997.3, 271.7 and 53.11 Hz). The frequencies deliberately avoid a short repeated period, making a duplicated block harder to mistake for the correct source.

Each video/audio sample begins on a large 10,000-second source clock. The production `CaptureTimestampNormalizer.copy` rebases real CMSampleBuffer timing metadata to zero; the fixture verifies each normalized video PTS exactly before encoding. No mocked recording engine/provider is used.

One AVAssetWriter encodes H.264/AAC continuously with `.mpeg4AppleHLS`, one-second preferred fragments and one-second maximum keyframe interval. Two concurrent readiness-driven native producers append video/PCM without restarting the session or writer. The actual production `FragmentStore(duration: 2, requiresAudio: true)` rotates these fragments into three logical parts, writes its journals, and calls its actual serial passthrough remux/validation path. The two-second logical interval is a test-only direct store parameter; it is not a change to the application's five-minute recording default.

Every emitted `segmentReady` MP4 is opened independently through `LocalMP4Asset.open`, preserving sandbox checks, bounded self-contained MP4 inspection, precise timing and the forbid-all-external-references policy. AVAssetReader actually decodes each H.264 frame to pixels and each AAC track to 48 kHz mono int16 PCM. A playable flag or matching byte count is never substituted for decoding.

## Checks and evidence

| Check | Proposed criterion |
| --- | --- |
| Logical segments | Exactly three ready, independent MP4 files; no native capture/recovery error |
| Video content | Decoded barcodes exactly equal 0…179 in sequence, including inverse-bit validation; zero missing/duplicated/reordered frames |
| Video origin/cadence | First video PTS within 1/60,000 s of zero; every within-part frame spacing within 1/60,000 s of 1/30 s |
| Visible audio | All actual decoded samples whose PTS lies inside each part's video presentation interval; total differs by at most two samples per part from the known 288,000-sample source |
| PCM packet continuity | Actual decoded visible timestamps have no gap/overlap larger than two 48 kHz samples, including adjacent-part global timing |
| Known waveform | Normalized correlation above 0.95 in 1,024-sample head/tail windows; best source lag within 48 samples (1 ms), searching ±2,048 samples |
| Digital silence at a boundary | No near-zero run longer than 24 samples (0.5 ms); measured directly on the decoded samples |
| Duplicate waveform blocks | Candidate 64/128/256/512/1,024/2,048-sample tail/head overlaps must not show relative difference below 0.02 |

AAC decoders may expose priming/padding outside the presentation range. The test records the raw decoded sample count separately, then clips samples **only by their actual PTS outside the known presentation interval** before checking playback continuity. It does not insert silence, interpolate timestamps, resample content, or hide an in-range gap. If native segment extraction omits an AAC packet that straddles the video boundary, the visible-count/timestamp/waveform checks are expected to fail. Preserve the evidence and fix the pipeline; do not call this a passed boundary test based on source inspection.

`BoundaryMetrics.json` contains per-part frame indices, first/last video PTS, video cadence error, raw/visible audio counts, actual audio start/end PTS, packet continuity error, waveform correlation/lag, and boundary silence/overlap measurements. The test attaches its JSON data to the XCTest result bundle before cleaning successful fixture files. A failure preserves its entire Application Support/NativeBoundaryTests/UUID directory, initialization/fragments/journals/MP4 files and `BoundaryFailure.json`, and prints that path. The failure JSON retains whatever measurements were reached and all native events/errors. Successful fixture cleanup only touches this test's unique directory.

The barcode and waveform checks qualify this specific synthetic codec path. They do not prove that every possible short repeated block is detectable, establish cross-device UTC clock accuracy, or certify physical USB capture, real-time encoder performance, thermal behavior, storage exhaustion, foreground transfer interaction or two-hour stability. Those remain separate hardware acceptance tests. A simulator result is not proof of capture-card compatibility or hardware encoding.

## Running on an Apple toolchain

From `engines/ipados`, inspect actual generated schemes with `xcodebuild -list`, and available destinations with `xcrun simctl list devices available`. Choose the package's actual CaptureCore scheme and an available iOS 17+ simulator UUID; use an actual signed iPad destination for device runs. A typical command template is:

```sh
xcodebuild -scheme CaptureCore \
  -destination 'platform=iOS Simulator,id=ACTUAL_SIMULATOR_UUID' \
  -only-testing:CaptureCoreTests/SegmentBoundaryIntegrationTests \
  -resultBundlePath /tmp/NativeBoundaryTests.xcresult test
```

The scheme/destination must come from that machine rather than an assumed model name. Resolve the pinned package dependencies first. Preserve the result bundle, exact commit, SDK/Xcode/OS/model and fixture evidence with the acceptance record. If the chosen simulator lacks a required encoder, report the unsupported native capability and run the fixture on a physical target; never replace it with a fake encoder and declare the native path passed.

## Upstream API inspection

Reviewed Apple's exact declaration JSON for these CoreMedia APIs on 3 December 2026 before writing the fixture:

- [CMSampleBufferCreateReadyWithImageBuffer](https://developer.apple.com/documentation/coremedia/cmsamplebuffercreatereadywithimagebuffer(allocator:imagebuffer:formatdescription:sampletiming:samplebufferout:))
- [CMSampleBufferCreateReady](https://developer.apple.com/documentation/coremedia/cmsamplebuffercreateready(allocator:databuffer:formatdescription:samplecount:sampletimingentrycount:sampletimingarray:samplesizeentrycount:samplesizearray:samplebufferout:))
- [CMAudioFormatDescriptionCreate](https://developer.apple.com/documentation/coremedia/cmaudioformatdescriptioncreate(allocator:asbd:layoutsize:layout:magiccookiesize:magiccookie:extensions:formatdescriptionout:))
- [CMBlockBufferReplaceDataBytes](https://developer.apple.com/documentation/coremedia/cmblockbufferreplacedatabytes(with:blockbuffer:offsetintodestination:datalength:))
- [CMBlockBufferCopyDataBytes](https://developer.apple.com/documentation/coremedia/cmblockbuffercopydatabytes(_:atoffset:datalength:destination:))

The fixture also uses the existing production AVAssetWriter/AVAssetReader and PCM keys already inspected in the native implementation. No private or invented media API is introduced.
