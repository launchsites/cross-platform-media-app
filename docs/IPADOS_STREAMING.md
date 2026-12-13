# Native iPad streaming integration

Implemented source, not compiled or hardware-qualified. The shared capture session owns video/audio; streaming never creates a MediaMixer or another AVCaptureSession. Recording and streaming fail independently. Native source: `engines/ipados/ios/studio_apple/Sources/studio_apple/NativeStreaming.swift`.

## Integration contract

Instantiate `NativeStreaming(event: ([String: Any]) -> Void)` once alongside the recording engine. `NativeStreaming.isAvailable` reflects whether both native HaishinKit modules were linked. A build without those modules returns an explicit unsupported error; it does not simulate a connection.

- `start(endpoint: String, streamKey: String, width: Int, height: Int, frameRate: Double, videoBitrate: Int = 6_000_000, audioEnabled: Bool = true) async throws`
- `stop() async`
- `snapshot() async -> [String: Any]`
- `submit(sampleBuffer: CMSampleBuffer, mediaType: AVMediaType)` synchronously admits an existing capture buffer to a bounded queue.

The capture engine calls submit for every actual video/audio sample before its recording-only guard. The caller owns source selection, permissions, the existing session, thermal/storage behavior, and coordinated foreground idle-timer leases. Stream keys come from Keychain and must not enter database metadata, diagnostics, captions or logs.

Root-level Flutter methods may use `configureStream`, `restoreStream`, `startStream`, `stopStream`, and `streamState`; the native plugin maps them to this module and Keychain. The module's native events are `streamingState` (streaming, streamState, streamReconnectAttempt), `streamingHealth` (health, bytesSent, bytesPerSecond, queuedBytes, videoBitrate), and `streamingFailure` (sanitized message). The plugin translates these into the shared stream-state model. RTMP does not change platform stream titles; no title API is invented.

## Actual pipeline

Captured video goes to the documented `RTMPStream.append(CMSampleBuffer)` and the upstream VideoToolbox encoder. HaishinKit 2.3.3's overload ignores audio sample buffers, so captured PCM is copied with Apple's `CMSampleBufferCopyPCMDataIntoAudioBufferList` into an owned AVAudioPCMBuffer. It is passed through `RTMPStream.append(AVAudioBuffer, when: AVAudioTime)` with a valid hostTime derived from the capture PTS. A sampleTime-only AVAudioTime is not sufficient: the inspected upstream RTMPTimestamp audio implementation reads hostTime. The platform AAC encoder is configured for 48 kHz, 160 kbps. Unexpected non-PCM capture audio fails streaming visibly while local recording can continue.

The ingress mailbox retains at most two video buffers and twelve audio buffers and drops the oldest buffer of an overflowing type. One drain task sends those samples to the stream actor. `setVideoInputBufferCounts(2)` also bounds the upstream raw-video input sequence. Native snapshots report actual ingress drop counters. Local recording never waits for a network call or stream encoder. The iPad may run two encoders simultaneously (recording and streaming); performance, encoder hardware selection, A/V synchronization and sustainable simultaneous quality require device measurements.

Endpoint validation accepts RTMP/RTMPS with a hostname and application path. Credentials in the URL, fragments, and query strings are rejected; the stream key/name is supplied separately. The normal preset requests H.264 High, a two-second keyframe interval, no frame reordering, aspect-preserving letterbox scaling and 6 Mbps video. Supported configuration bounds are 1920×1080 or lower, 30/60 FPS, and 0.5–12 Mbps; these are source constraints, not evidence that every device can sustain every mode.

The connection/publish path uses native RTMPConnection/RTMPStream status streams, not invented callbacks. Initial and runtime reconnection use five bounded attempts with 1/2/4/8-second delays between failed attempts. Each attempt uses a 10-second connection timeout and 10-second request timeout. Explicit stop invalidates the connection generation, cancels reconnection/status tasks, and closes only streaming resources. A stream failure never calls recording stop. Upstream server error descriptions are not forwarded because servers may echo stream keys. The app must not enable upstream trace logging in normal builds.

Network reports come from the public StreamBitRateStrategy callback. A wrapper forwards real counters and invokes the existing `StreamVideoAdaptiveBitRateStrategy` rather than inventing throughput estimates. The actual current bitrate, queued bytes, bytes/second and insufficient-bandwidth state inform the app's transfer-priority policy; that policy must pause or limit independent file uploads while streaming is congested.

## Dependency and upstream inspection

Pin `.package(url: "https://github.com/HaishinKit/HaishinKit.swift", exact: "2.3.3")` and link products `HaishinKit` and `RTMPHaishinKit`. This upstream release uses Swift tools 6.0 and requires an appropriate Xcode 16+ compiler. Pinning the direct release does not resolve its transitive version ranges: generate and retain Package.resolved on the actual macOS build before distribution. This Linux environment cannot supply a verified transitive lock or native binary.

Official tagged sources inspected on 2 December 2026:

- [RTMPStream.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/RTMPHaishinKit/Sources/RTMP/RTMPStream.swift): append overloads, codecs, publish/close, async status events.
- [RTMPConnection.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift): connection/request timeout units, native TLS and status stream.
- [StreamConvertible.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/HaishinKit/Sources/Stream/StreamConvertible.swift): public bounded-video-input and bitrate-strategy setters.
- [OutgoingStream.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/HaishinKit/Sources/Stream/OutgoingStream.swift): bounded bufferingNewest video sequence when configured.
- [RTMPTimestamp.swift](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/RTMPHaishinKit/Sources/RTMP/RTMPTimestamp.swift), AudioCodec.swift, AudioCodecSettings.swift, VideoCodecSettings.swift, StreamBitRateStrategy.swift and NetworkMonitorReport.swift: timestamp, PCM conversion/encoding, actual settings and network counters.
- [CMSampleBufferCopyPCMDataIntoAudioBufferList](https://developer.apple.com/documentation/coremedia/cmsamplebuffercopypcmdataintoaudiobufferlist(_:at:framecount:into:)): exact Swift argument labels and integer frame-count types.

HaishinKit is BSD-3-Clause upstream; retain its exact license and bundled/transitive notices in the release packet. No upstream source is copied into this implementation.

## Remaining verification

No native compiler or physical iPad was available. The source is not a claim of successful RTMP publishing. Required checks: Xcode compilation/linking and Package.resolved; hardware 1080p30/60 video plus HDMI audio; AAC and H.264 properties at the receiver; initial A/V offset and long-run drift; real RTMPS certificate failures; wrong/expired keys without secret leakage; network loss and five-attempt recovery; deliberate stop during connect/reconnect; no effect on local segments after stream failure; capture disconnect and backgrounding; two-hour simultaneous recording/upload/streaming CPU, memory, dropped-frame and thermal measurements. Capabilities must be presented with their actual qualification status.
