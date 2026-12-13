# iPad capture acceptance record

Every item is **unverified**. A Linux tool run, simulator, advertised resolution, or successful discovery is not evidence of capture compatibility. Keep the completed record with a release, including actual output files and machine-readable measurements. Do not publish a recommended capture-card model before this passes.

## Record the setup

- App commit, dependency lockfile hash, Xcode/SDK/build versions and signing method.
- iPad model, storage capacity and free space, iPadOS version, power source and thermal conditions.
- Capture-card manufacturer/model/firmware, USB UVC/UAC descriptors, cable/hub and power delivery arrangement.
- HDMI source, its actual HDMI output mode, passthrough mode if present, USB capture format and pixel format.
- Stable video device identifier, selected format index, frame-rate range, selected audio route UID/type, actual sample rate and channels.

For the base A16 iPad, the USB-C port operates at USB 2.0 bandwidth. Test it directly. Do not infer that a card's 4K HDMI input or passthrough is a 4K USB capture mode. Compressed transport modes may be needed; the app must accept only modes the complete native pipeline can sustain. Test alternate compatible cards to rule out hardcoded assumptions.

## Build and native API checks

1. Resolve the workspace with the pinned Flutter SDK. Generate the iOS plugin registry on macOS and inspect that `studio_apple` is registered exactly once.
2. Build `apps/studio/ios/Runner.xcworkspace` using the current Xcode selected for the release; retain build logs and warnings. Check SwiftPM native sources and privacy manifest are included. CocoaPods fallback must be tested separately if used.
3. Run the CaptureCore XCTest target on an iOS simulator or device. It exercises policy, recovery and synthetic media through the native codec, writer, remux and decoder. Physical capture uses the connected hardware in the next section.
4. Confirm bundle identifier and signing team belong to the installer, target family is iPad, minimum deployment is iOS 17, and there are no unexpected entitlements or background modes.
5. Verify microphone/camera permission text, denial recovery, Keychain read/write/delete, and native Files/share-sheet behavior. Confirm secrets never appear in logs or metadata.

## Minimum successful capture

- Connect a known HDMI source with moving frame counters, visible timestamps and deterministic stereo audio pulses. Confirm HDCP-free source output and document any console/audio-output settings.
- Enumerate UVC external video and USB audio independently. Confirm the previous device's stable identifier is restored after reconnecting.
- Select an actual supported 1920×1080 mode. Start with 30 FPS; test 60 FPS only after 30 is stable. Verify the decoded output width, height, cadence and AAC sample rate/channels with a second tool.
- Validate the preview preserves aspect ratio. Confirm no internal camera starts without an explicit test-source choice.
- Record HDMI audio and validate both channels, no clipping, channel order, no unintended internal microphone sound, and no monitoring feedback.
- Play each exported MP4 in Files/Quick Look and on a Windows system. Import it into CapCut and Premiere Pro and verify picture, sound, duration and scrubbing before marking either editor compatible.

## Continuous segmentation and timing

1. Use at least 20 minutes of controlled content and a short configured test interval (10–30 seconds) to get many boundaries quickly; repeat with the default five minutes.
2. Count decoded frame sequence numbers across every boundary. Require zero missing/duplicated frames; examine keyframe and DTS/PTS continuity. Record the measurement method and logs. File byte counts alone cannot prove this.
3. Compare the native segment report earliest PTS/duration with the fragmented asset's track timeRanges. Confirm the same source offset is removed from all tracks in the standard MP4. Check audio encoder priming and last-fragment duration.
4. Measure the position of audio pulses relative to video counters before/after every boundary. Record maximum gap, overlap and A/V offset in milliseconds and frames. Do not translate the 250 ms validation threshold into an accuracy claim.
5. Force the file-size path separately at a reduced threshold in a test build. Confirm boundary rotation, container overhead and independent playability; restore production constants before packaging.
6. Kill the app during fragment write, journal replacement, MP4 remux and after part finalization. Reopen and recover without uploading `.partial`/fragment intermediates or duplicating an existing final MP4.
7. Verify low-space stop leaves enough space for all closed parts to be converted and keeps every original. Fill storage in a controlled disposable test, never on the user's only copy of footage.

## Faults and privacy

- Disconnect/reconnect video cable, USB capture card and audio input separately; selected input must never silently switch to a camera/webcam microphone.
- Change an audio route while recording; an unexpected route loss stops capture and retains completed segments.
- Lock iPad, change foreground app, accept an interrupting call, revoke permission, and trigger session interruptions. Confirm understandable messages, honest recording state, restored idle timer, and recoverable completed parts. No unsupported background recording or transfer behavior is promised.
- Turn off the network while recording and while sharing; local capture continues while the independent queue persists. Reopen to resume completed jobs and show “Recording saved. Keep the app open to finish sharing.” when appropriate.
- Confirm recording destination/workspace and sharing consent are visible before record. No automatic upload can originate from `segmentClosed` or failed validation events.

## Endurance and performance release gate

Record at least **two continuous hours on the actual A16 iPad** with the chosen card. Repeat on every other configuration claimed supported. Measure decoded frame continuity, A/V offset, long-run clock drift, CPU, resident/peak memory, encoder path, thermal state, free capacity, dropped-frame counters and writer backpressure. Include a powered-hub case if required for practical use.

Repeat with foreground automatic sharing and segment conversion active. Where livestreaming is part of the intended setup, qualify simultaneous recording and streaming on the same hardware. Verify no sustained memory growth from `AVAssetWriterDelegate` fragment delivery and no remux backlog that exhausts storage. Confirm completed segments are independently usable after the Flutter UI is terminated.

## Sign-off fields

| Requirement | Measured result | Evidence file | Device/setup | Pass/fail |
| --- | --- | --- | --- | --- |
| 1080p30 HDMI video+audio | Not measured | — | — | Unverified |
| 1080p60 video+audio | Not measured | — | — | Unverified |
| Segment continuity | Not measured | — | — | Unverified |
| Crash/low-space recovery | Not measured | — | — | Unverified |
| Two-hour endurance | Not measured | — | — | Unverified |
| Capture+sharing performance | Not measured | — | — | Unverified |
| CapCut import/playback | Not measured | — | — | Unverified |
| Premiere import/playback | Not measured | — | — | Unverified |
| SideStore update/renewal preserves data | Not measured | — | — | Unverified |

A release should name only hardware configurations with a completed evidence record. A failed ambitious mode must be hidden or explicitly unavailable; keep a verified lower mode instead of masking degraded performance.
