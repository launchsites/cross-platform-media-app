# Native stream overlays

Implemented source; Apple compilation, WebKit behavior and physical GPU/capture verification remain unverified. Overlays are explicit opt-in, default off, and affect only the livestream. Local recording buffers never pass through the compositor. This is not a qualification of simultaneous recording, uploading and overlay streaming on any particular iPad.

## Contracts and actual supported sources

`NativeStreaming.configureOverlays(arguments: ["layers": [...]]) async throws` replaces the configuration with up to eight ordered layers. Later layers draw over earlier ones. Each layer has a unique `id` (up to 64 alphanumeric/underscore/hyphen UTF-8 bytes), a supported `kind`, normalized top-left `x`, `y`, `width`, `height`, optional `opacity` (default one), and optional `visible` (default true). Bounds must fit the frame. Image/video/browser rasters preserve aspect ratio and center inside their assigned box.

`updateOverlay(arguments: ["id": ..., "text": ...])`, or the corresponding actual `value`/`messages` input, changes cached text/chat/counter contents. `removeOverlay(layerId: String? = nil) async` removes one layer or all layers; a missing ID is idempotent. The legacy `configureOverlay(arguments:)` remains compatible and supplies ID `default` when absent. The Flutter plugin names are `configureStreamOverlays`, `updateStreamOverlay`, and `removeStreamOverlay`; the single-layer method remains `configureStreamOverlay`.

| Kind | Required source input | Actual behavior and limits |
| --- | --- | --- |
| `text` | `text` | Cached UIKit raster; 512 characters / 4096 bytes; rejects text exceeding a 1632×1024 raster |
| `image` | sandbox `imagePath` | ImageIO thumbnail; source ≤20 MB, ≤16,777,216 pixels, ≤8192 on either side; cached raster ≤2048 pixels on either side |
| `video` | sandbox `videoPath`; explicit optional `loop` bool defaults false | At most one; local MP4, ≤512 MB, coded frame area ≤1920×1080 and either side ≤1920; video-track-only AVAssetReader worker, never audio playback |
| `chat` | actual `messages` array or explicitly supplied display `text` | Accepts at most 256 messages, renders the latest three actual messages; each author capped at 40 characters and message text at 120 |
| `counter` | actual nonnegative integer `value`, optional `label`, or explicitly supplied display `text` | No default or invented numeric value; rejects missing, fractional, Boolean, negative and unsafe integer values |
| `browser` | explicit HTTPS `url` | At most one; nonpersistent WKWebView, visible in-app preview while publishing; at most two snapshots/second with cached raster ≤1024×576 |

Native chat/counter sources do not invent APIs or fetch account data. The application supplies actual authorized API responses or display status text, such as “Subscriber count unavailable.” Missing numeric data never becomes a fabricated zero. Changing between supplied text and typed values/messages clears the previous representation. Cache updates coalesce to at most four rasterizations/second with one pending update task. Empty chat is `waitingForContent` and draws nothing. Long chat is explicitly a bounded latest-message display, not a complete transcript.

```json
{
  "layers": [
    {"id":"title","kind":"text","text":"Playing together","x":0.04,"y":0.04,"width":0.4,"height":0.16},
    {"id":"count","kind":"counter","label":"Viewers","value":12,"x":0.75,"y":0.04,"width":0.2,"height":0.12}
  ]
}
```

The number above illustrates the input shape; production never inserts example values automatically. Hidden layers remain in the eight-layer configuration limit and do not activate video/browser resources. There can be at most one video and one browser even if hidden.

## Bounded compositor and clean recordings

`StreamOverlayCompositor.swift` reads original capture pixels and renders the current ordered source images through a Metal Core Image context into a separate BGRA IOSurface. It never writes to a capture pixel buffer. The original sample still goes directly to the recording writer. No MediaMixer, second capture session, browser per gameplay frame, or display-link resampling is used.

Every output allocation uses `CVPixelBufferPoolCreatePixelBufferWithAuxAttributes` with allocation threshold **three**. Retained encoder buffers cause an immediate stream-frame drop instead of an unbounded pool allocation or a wait on the capture queue. Core Image intermediate caching is disabled. This bounds the application's output pool; driver/framework temporary GPU memory still requires measurement. Unsupported or changing source frame formats fail visibly instead of repeatedly creating pools. Output PTS, DTS and duration come from the actual capture sample through CMSampleTimingInfo; video-overlay time is relative to the first actual streamed frame.

All mutable compositor metadata, rendering/pool state and counters are lock-protected. Async methods copy work before awaiting and never hold a lock across an await. Source activation, stop, shutdown and removal use a serialized async lifecycle chain with generation checks: stale activation cannot start later layers after stop, and stale cleanup cannot close a newer activation. Removed sources are permanently disposed. Transport close detaches that generation's connection/watch tasks before awaiting overlay teardown; old stop/failure completions cannot close or clear a newer stream.

Optional source failure produces a per-layer error while other layers and the RTMP connection continue. A browser activation error is never misreported as a bad stream key or retried through the RTMP network connection loop. Pool/render failures contribute actual stream drop counters. GPU resource contention may still affect recording performance despite independent control paths; physical endurance testing is required.

## Local video behavior

Video input passes the same sandbox rules and hardened LocalMP4Asset container validation used by other native media operations. Both presentation dimensions and actual coded format-description dimensions are checked before constructing a decoder, so a small declared track size cannot hide an oversized coded frame. The only AVAssetReader output is the video track: no AVPlayer or audio output exists, so overlay-video audio cannot contaminate HDMI/microphone capture.

A first real frame is decoded during explicit configuration to reject unusable sources. During streaming, a utility worker keeps only a latest image and at most one future sample; it decodes at most six samples per request and seeks forward after a large backlog. Rendering only reads the cache and never waits for file decoding. Missing/late overlay frames leave the underlying gameplay visible. A new stream or loop clears the previous cached frame to avoid flashing a previous stream's last frame. Looping occurs only when explicitly enabled; without looping the layer disappears at its actual source duration. This bounded latest-frame behavior is not a claim of frame-perfect overlay playback under load.

## Browser safety and lifecycle

The browser source accepts only explicitly configured HTTPS URLs without user-info credentials. The page may contact its own service and HTTPS subresources; this optional third-party connection must be explained to the user. URL query tokens stay in memory and never enter native events/logs. Root-level storage of such URLs must follow the application's credential/privacy rules.

The WKWebView uses an ephemeral data store, no user interaction or developer inspection, denies camera/microphone requests, disables new windows/downloads/file navigation, and rejects top-level navigation or redirects outside the original HTTPS origin. HTTP error responses fail the source. HTML media requires user activation, document-start restrictions block media playback constructors, and the official `setAllMediaPlaybackSuspended(true, completionHandler: nil)` fence prevents the page or user from resuming media playback. No browser audio is intentionally played.

A small labeled native browser preview is mounted inside the foreground app window only after publishing is accepted. The renderer uses real WKWebView snapshots with one in-flight request and a 500 ms minimum interval; viewport/snapshot scaling caps the retained raster at 1024×576. No synthetic blank image is marked ready. Before an actual snapshot, status remains `loading`; successful capture is `snapshotAvailable`. This does not certify the correctness of an external webpage's contents.

Stop, failure, disconnect/reconnect and replacement cancel the snapshot task, suspend/unload the page, remove the view and clear cached pixels. Generation checks discard stale WebKit results and callbacks. A failed browser is unmounted until a new live transition or explicit replacement. It does not continue running hidden page networking while marked failed. WKWebView process cleanup and network shutdown must still be verified on the actual OS.

## Observable state

Snapshots include `streamOverlayEnabled`, `streamOverlayKind`, `streamOverlayLayerCount`, `streamOverlayVisibleLayerCount`, ordered `streamOverlayKinds`, per-source `streamOverlaySources`, actual `streamOverlayDroppedFrames`, and `streamOverlayCapabilities` (`kinds`, maxLayers=8, maxVideoLayers=1, maxBrowserLayers=1, browserMaximumFramesPerSecond=2, browserBackgroundExecution=false).

`streamingOverlayChanged` includes enabled/layerCount/kinds/source states. `streamingOverlaySourceState` includes the layer ID, kind, phase and a sanitized failure message. `streamingOverlayPerformance` reports the actual cumulative render drop count and reason on the first and every thirtieth drop. Events exclude page URLs, display text, chat contents, account values and credentials. All physical qualification flags remain false until evidence exists.

## Upstream API inspection and remaining checks

Reviewed official Apple documentation for [WKWebView snapshots](https://developer.apple.com/documentation/webkit/wkwebview/takesnapshot(with:completionhandler:)), whose async signature is **takeSnapshot(configuration:)**, [media permission decisions](https://developer.apple.com/documentation/webkit/wkuidelegate/webview(_:requestmediacapturepermissionfor:initiatedbyframe:type:decisionhandler:)), and [setAllMediaPlaybackSuspended](https://developer.apple.com/documentation/webkit/wkwebview/setallmediaplaybacksuspended(_:completionhandler:)). AVAssetReader/AVAssetReaderTrackOutput use documented local track reading. [CVPixelBufferPool allocation](https://developer.apple.com/documentation/corevideo/cvpixelbufferpoolcreatepixelbufferwithauxattributes(_:_:_:_:)) and [sample timing](https://developer.apple.com/documentation/coremedia/cmsamplebuffergetsampletiminginfo(_:at:timinginfoout:)) APIs provide output bounds/timing.

HaishinKit 2.3.3's direct stream sample API lacks public composition entry points. Its [manual mixer](https://github.com/HaishinKit/HaishinKit.swift/blob/2.3.3/HaishinKit/Sources/Mixer/MediaMixer.swift) avoids another capture session but uses unbounded AsyncStreamedFlow inputs and per-input ScreenActor tasks. The bounded native compositor deliberately avoids that path.

`OverlayPolicyTests.swift` contains eight native policy tests covering order/IDs, limits, rectangles, real counter values, provided status text, bounded chat, HTTPS/origin restrictions, and download/window/file denial. These XCTest sources have **not run** on this Linux machine. Swift grammar parsing is not compilation or framework verification.

Before release: compile/run the native suite on Xcode; validate every source on a physical iPad; confirm video reader bounds/audio isolation, browser media denial/origin/download behavior, first snapshots and failure teardown, rapid stop/start/reconfigure lifecycle, no network after browser stop, ordered transparency/visibility, original recording pixels unchanged, timestamp/color fidelity, output pool exhaustion, actual drop notifications, and two-hour simultaneous capture/upload/streaming with all supported overlay combinations. Record GPU/CPU, memory and thermal measurements before qualifying a device/preset.
