import AVFoundation
import Foundation
import VideoToolbox
#if canImport(HaishinKit) && canImport(RTMPHaishinKit)
import HaishinKit
import RTMPHaishinKit
import Logboard
#endif

/// The capture engine remains the only AVCaptureSession owner. This adapter
/// admits a bounded number of existing buffers; it never blocks recording on RTMP.
final class NativeStreaming: @unchecked Sendable {
    private struct Sample {
        let buffer: CMSampleBuffer
        let mediaType: AVMediaType
    }
    private let lock = NSLock()
    private var pending: [Sample] = []
    private var accepting = false
    private var starting = false
    private var operationEpoch = 0
    private var draining = false
    private var droppedVideo = 0
    private var droppedAudio = 0
    private let event: ([String: Any]) -> Void
    #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
    private let transport: StreamingTransport
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    init(event: @escaping ([String: Any]) -> Void) {
        self.event = event
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        // RTMP trace commands contain stream keys and authenticated query strings.
        // Replace the upstream appenders before constructing any connection.
        LBLogger.with(kHaishinKitIdentifier).appender = PrivateStreamingLogAppender()
        LBLogger.with(kRTMPHaishinKitIdentifier).appender = PrivateStreamingLogAppender()
        self.transport = StreamingTransport(event: event)
        #endif
    }

    func start(endpoint: String, streamKey: String, width: Int, height: Int,
               frameRate: Double, videoBitrate: Int = 6_000_000,
               audioEnabled: Bool = true) async throws {
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        let token = try beginStart()
        do {
            try await transport.start(endpoint: endpoint, streamKey: streamKey,
                width: width, height: height, frameRate: frameRate,
                videoBitrate: videoBitrate, audioEnabled: audioEnabled)
            guard finishStart(token: token, successful: true) else { throw CancellationError() }
        } catch {
            _ = finishStart(token: token, successful: false)
            throw error
        }
        #else
        throw CaptureFailure.unavailable("This build does not contain the native streaming dependency.")
        #endif
    }

    func stop() async {
        setAccepting(false)
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        await transport.stop()
        #endif
    }

    func configureOverlay(arguments: [String: Any]) async throws {
        var single = arguments
        if single["id"] == nil { single["id"] = "default" }
        try await configureOverlays(arguments: ["layers": [single]])
    }

    func configureOverlays(arguments: [String: Any]) async throws {
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        let layers = try OverlayLayerDefinition.parse(arguments: arguments)
        if layers.isEmpty { try await transport.setOverlay(nil); return }
        let prepared = try await StreamOverlayCompositor.makeLayers(arguments: arguments, event: event)
        try await transport.setOverlay(prepared)
        #else
        throw CaptureFailure.unavailable("This build does not contain the native streaming dependency.")
        #endif
    }

    func updateOverlay(arguments: [String: Any]) async throws {
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        try await transport.updateOverlay(arguments: arguments)
        #else
        throw CaptureFailure.unavailable("This build does not contain the native streaming dependency.")
        #endif
    }

    func removeOverlay(layerId: String? = nil) async {
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        await transport.removeOverlay(layerId: layerId)
        #endif
    }

    func snapshot() async -> [String: Any] {
        #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
        var result = await transport.snapshot()
        #else
        var result: [String: Any] = ["streamingSupported": false, "streaming": false, "streamState": "unavailable"]
        #endif
        let counts = dropCounts()
        result["streamDroppedVideoBuffers"] = counts.0
        result["streamDroppedAudioBuffers"] = counts.1
        result["physicalValidationComplete"] = false
        return result
    }

    /// Called on the capture queue before the recording-only guard. At most two
    /// video and twelve audio buffers wait here; the upstream video queue is also bounded.
    func submit(sampleBuffer: CMSampleBuffer, mediaType: AVMediaType) {
        guard CMSampleBufferDataIsReady(sampleBuffer), mediaType == .video || mediaType == .audio else { return }
        lock.lock()
        guard accepting else { lock.unlock(); return }
        let limit = mediaType == .video ? 2 : 12
        if pending.filter({ $0.mediaType == mediaType }).count >= limit,
           let index = pending.firstIndex(where: { $0.mediaType == mediaType }) {
            pending.remove(at: index)
            if mediaType == .video { droppedVideo += 1 } else { droppedAudio += 1 }
        }
        pending.append(Sample(buffer: sampleBuffer, mediaType: mediaType))
        let launch = !draining
        draining = true
        lock.unlock()
        if launch { Task { await drain() } }
    }

    private func beginStart() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard !starting else { throw CaptureFailure.unavailable("A livestream is already starting.") }
        starting = true; operationEpoch += 1; return operationEpoch
    }
    private func finishStart(token: Int, successful: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard token == operationEpoch else { return false }
        starting = false
        if successful { accepting = true; pending.removeAll(); droppedVideo = 0; droppedAudio = 0 }
        return true
    }
    private func setAccepting(_ value: Bool) {
        lock.lock()
        accepting = value
        if !value { operationEpoch += 1; starting = false }
        pending.removeAll()
        if value { droppedVideo = 0; droppedAudio = 0 }
        lock.unlock()
    }
    private func takeNext() -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, !pending.isEmpty else { draining = false; return nil }
        return pending.removeFirst()
    }
    private func dropCounts() -> (Int, Int) {
        lock.lock(); defer { lock.unlock() }
        return (droppedVideo, droppedAudio)
    }
    private func drain() async {
        while let sample = takeNext() {
            #if canImport(HaishinKit) && canImport(RTMPHaishinKit)
            await transport.append(sample.buffer, mediaType: sample.mediaType)
            #endif
        }
    }
}

#if canImport(HaishinKit) && canImport(RTMPHaishinKit)
/// Upstream diagnostics may include protocol payloads. Only our explicitly
/// sanitized connection/health events reach application diagnostics.
private struct PrivateStreamingLogAppender: LBLoggerAppender {
    func append(_ logboard: LBLogger, level: LBLogger.Level, message: [Any],
                file: StaticString, function: StaticString, line: Int) {}
    func append(_ logboard: LBLogger, level: LBLogger.Level, format: String,
                arguments: any CVarArg, file: StaticString, function: StaticString, line: Int) {}
}

/// HaishinKit 2.3.3 actual public APIs. No MediaMixer is created, so this actor
/// cannot compete with recording for the external capture device or audio route.
private actor StreamingTransport {
    private struct Configuration {
        let endpoint: String
        let key: String
        let width: Int
        let height: Int
        let frameRate: Double
        let bitrate: Int
        let audioEnabled: Bool
    }
    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var configuration: Configuration?
    private var overlay: StreamOverlayCompositor?
    private var overlayGeneration = 0
    private var overlayDroppedFrames = 0
    private var desired = false
    private var generation = 0
    private var state = "stopped"
    private var retry = 0
    private var setupTransportFailed = false
    private var connectionEpoch = 0
    private var connectionWatch: Task<Void, Never>?
    private var streamWatch: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?
    private let event: ([String: Any]) -> Void

    init(event: @escaping ([String: Any]) -> Void) { self.event = event }

    func start(endpoint: String, streamKey: String, width: Int, height: Int,
               frameRate: Double, videoBitrate: Int, audioEnabled: Bool) async throws {
        guard !desired else { throw CaptureFailure.unavailable("A livestream is already starting or running.") }
        guard let url = URLComponents(string: endpoint),
              ["rtmp", "rtmps"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              !url.path.isEmpty,
              !streamKey.isEmpty, streamKey.utf8.count <= 4096,
              !streamKey.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              (16...1920).contains(width), (16...1080).contains(height),
              CapturePolicy.supportsGameplayRate(frameRate), (500_000...12_000_000).contains(videoBitrate) else {
            throw CaptureFailure.unavailable("Choose a valid RTMP or RTMPS server, stream key, and supported stream quality.")
        }
        configuration = Configuration(endpoint: endpoint, key: streamKey, width: width,
            height: height, frameRate: frameRate, bitrate: videoBitrate, audioEnabled: audioEnabled)
        overlayDroppedFrames = 0
        overlay?.resetForNewStream()
        desired = true
        generation += 1
        let token = generation
        do { try await connectWithRetries(token: token) }
        catch {
            if token == generation {
                desired = false
                configuration = nil
            }
            throw error
        }
    }

    func stop() async {
        desired = false
        generation += 1
        let token = generation
        reconnect?.cancel(); reconnect = nil
        await closeTransport()
        guard token == generation else { return }
        configuration = nil
        state = "stopped"
        retry = 0
        emitState()
    }

    func snapshot() -> [String: Any] {
        ["streamingSupported": true, "streaming": state == "live", "streamState": state,
         "streamReconnectAttempt": retry, "streamTitleSupported": false,
         "streamOverlayEnabled": overlay != nil, "streamOverlayKind": overlay?.kind ?? "",
         "streamOverlayLayerCount": overlay?.layerCount ?? 0, "streamOverlayVisibleLayerCount": overlay?.visibleLayerCount ?? 0, "streamOverlayKinds": overlay?.kinds ?? [],
         "streamOverlaySources": overlay?.sourceStates ?? [], "streamOverlayDroppedFrames": overlayDroppedFrames,
         "streamOverlayCapabilities": ["kinds": OverlayLayerDefinition.supportedKinds,
             "maxLayers": 8, "maxVideoLayers": 1, "maxBrowserLayers": 1,
             "browserMaximumFramesPerSecond": 2, "browserBackgroundExecution": false]]
    }

    func setOverlay(_ compositor: StreamOverlayCompositor?) async throws {
        overlayGeneration += 1
        let token = overlayGeneration
        let previous = overlay
        overlay = nil
        await previous?.shutdown()
        guard token == overlayGeneration else { await compositor?.shutdown(); throw CancellationError() }
        overlay = compositor
        do {
            if desired, state == "live" { try await compositor?.setLive(true) }
            guard token == overlayGeneration else { await compositor?.shutdown(); throw CancellationError() }
            emitOverlayState()
        } catch {
            await compositor?.shutdown()
            if token == overlayGeneration { overlay = nil; emitOverlayState() }
            throw error
        }
    }

    func updateOverlay(arguments: [String: Any]) async throws {
        guard let current = overlay else { throw CaptureFailure.unavailable("Configure the overlay layer first.") }
        try await current.update(arguments: arguments)
        if overlay === current { emitOverlayState() }
    }

    func removeOverlay(layerId: String?) async {
        guard let layerId else { try? await setOverlay(nil); return }
        guard let current = overlay else { return }
        await current.removeLayer(id: layerId)
        guard overlay === current else { return }
        if current.layerCount == 0 {
            await current.shutdown()
            guard overlay === current else { return }
            overlay = nil
        }
        emitOverlayState()
    }

    private func emitOverlayState() {
        event(["type": "streamingOverlayChanged", "enabled": overlay != nil,
            "kind": overlay?.kind ?? "", "layerCount": overlay?.layerCount ?? 0,
            "kinds": overlay?.kinds ?? [], "sources": overlay?.sourceStates ?? [],
            "physicalValidationComplete": false])
    }

    func append(_ sample: CMSampleBuffer, mediaType: AVMediaType) async {
        guard desired, state == "live", let stream, let configuration else { return }
        if mediaType == .video {
            if let overlay {
                guard let composed = overlay.render(sample) else {
                    overlayDroppedFrames += 1
                    if overlay.droppedFrames == 1 || overlay.droppedFrames % 30 == 0 {
                        event(["type": "streamingOverlayPerformance", "droppedFrames": overlayDroppedFrames,
                            "reason": overlay.lastDropReason,
                            "message": "A livestream frame was skipped while drawing the overlay."])
                    }
                    return
                }
                await stream.append(composed)
            } else {
                await stream.append(sample)
            }
        } else if mediaType == .audio, configuration.audioEnabled {
            guard let description = CMSampleBufferGetFormatDescription(sample),
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  basic.pointee.mFormatID == kAudioFormatLinearPCM,
                  let format = AVAudioFormat(streamDescription: basic) else {
                await failAudio(); return
            }
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, count <= 48_000,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                await failAudio(); return
            }
            pcm.frameLength = AVAudioFrameCount(count)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
                frameCount: Int32(count), into: pcm.mutableAudioBufferList)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard status == noErr, pts.isNumeric, pts.seconds.isFinite, pts.seconds >= 0 else {
                await failAudio(); return
            }
            // HaishinKit's RTMPTimestamp<AVAudioTime> uses hostTime, not sampleTime.
            // Preserve the capture clock's elapsed seconds in the host-time representation.
            let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: pts.seconds))
            await stream.append(pcm, when: when)
        }
    }

    private func failAudio() async {
        desired = false
        generation += 1
        let token = generation
        await closeTransport()
        guard token == generation else { return }
        configuration = nil
        state = "failed"
        event(["type": "streamingFailure", "streamState": state,
               "message": "The selected HDMI audio could not be streamed. Local recording can continue."])
        emitState()
    }

    private func connectWithRetries(token: Int) async throws {
        guard let configuration else { throw CancellationError() }
        for attempt in 0..<5 {
            guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
            retry = attempt
            state = attempt == 0 ? "connecting" : "reconnecting"
            emitState()
            do {
                try await establish(configuration, token: token)
                guard desired, token == generation, !Task.isCancelled else {
                    if token == generation { await closeTransport() }
                    throw CancellationError()
                }
                await activateCurrentOverlay(token: token)
                guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
                // Status events can arrive during an optional MainActor/WebKit
                // setup await while state is still connecting. Confirm the real
                // transport survived instead of announcing a dead connection.
                guard let activeConnection = connection, let activeStream = stream else {
                    throw CaptureFailure.unavailable("The livestream disconnected during setup.")
                }
                let connected = await activeConnection.connected
                let publishing = await activeStream.readyState == .publishing
                guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
                guard connected, publishing, !setupTransportFailed else {
                    throw CaptureFailure.unavailable("The livestream disconnected during setup.")
                }
                state = "live"
                emitState()
                return
            } catch {
                if token == generation { await closeTransport() }
                guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
                if attempt == 4 {
                    state = "failed"
                    event(["type": "streamingFailure", "streamState": state,
                        "message": "The livestream could not connect. Check your server and stream key. Local recording can continue."])
                    emitState()
                    // Never propagate upstream error descriptions: RTMP responses can echo credentials.
                    throw CaptureFailure.unavailable("The livestream could not connect after five attempts.")
                }
                try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
            }
        }
    }

    private func activateCurrentOverlay(token: Int) async {
        while desired, token == generation, !Task.isCancelled {
            let revision = overlayGeneration
            let candidate = overlay
            do { try await candidate?.setLive(true) }
            catch {
                // Cleanup and errors belong only to the still-current stream
                // and configuration. Old setup must not stop a newer overlay.
                if desired, token == generation, revision == overlayGeneration {
                    try? await candidate?.setLive(false)
                    if desired, token == generation, revision == overlayGeneration {
                        event(["type": "streamingOverlaySourceState", "phase": "failed",
                            "message": "An optional overlay could not start. The livestream connection can continue."])
                    }
                }
            }
            guard desired, token == generation, !Task.isCancelled else { return }
            if revision == overlayGeneration { return }
            // A configuration replaced the previous one while setup awaited
            // WebKit. Activate that latest configuration on the same live RTMP.
        }
    }

    private func establish(_ configuration: Configuration, token: Int) async throws {
        setupTransportFailed = false
        connectionEpoch += 1
        let attempt = connectionEpoch
        let connection = RTMPConnection(timeout: 10, requestTimeout: 10_000, qualityOfService: .userInitiated)
        let stream = RTMPStream(connection: connection)
        self.connection = connection
        self.stream = stream
        await stream.setVideoInputBufferCounts(2)
        try await stream.setVideoSettings(VideoCodecSettings(videoSize: CGSize(width: CGFloat(configuration.width),
            height: CGFloat(configuration.height)), bitRate: configuration.bitrate,
            profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
            scalingMode: .letterbox, bitRateMode: .average, maxKeyFrameIntervalDuration: 2,
            allowFrameReordering: false, expectedFrameRate: configuration.frameRate))
        try await stream.setAudioSettings(AudioCodecSettings(bitRate: 160_000,
            sampleRate: 48_000, format: .aac))
        await stream.setBitRateStrategy(StreamingNetworkStrategy(maximum: configuration.bitrate, event: event,
            congested: { [weak self] reason, queued, sent in
                Task { await self?.networkCongested(token: token, attempt: attempt,
                    reason: reason, queuedBytes: queued, bytesSent: sent) }
            }))
        let connectionStatuses = await connection.status
        let streamStatuses = await stream.status
        guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
        connectionWatch = Task { [weak self] in
            for await status in connectionStatuses {
                guard !Task.isCancelled else { break }
                await self?.received(code: status.code, failed: status.level == "error", token: token, attempt: attempt)
            }
        }
        streamWatch = Task { [weak self] in
            for await status in streamStatuses {
                guard !Task.isCancelled else { break }
                await self?.received(code: status.code, failed: status.level == "error", token: token, attempt: attempt)
            }
        }
        _ = try await connection.connect(configuration.endpoint)
        guard desired, token == generation, !Task.isCancelled else { throw CancellationError() }
        _ = try await stream.publish(configuration.key)
    }

    private func networkCongested(token: Int, attempt: Int,
                                  reason: StreamingBackpressurePolicy.Reason,
                                  queuedBytes: Int, bytesSent: Int) {
        guard desired, token == generation, attempt == connectionEpoch else { return }
        // Actual upstream counters only. Never include endpoints, stream keys,
        // account identities or transport error descriptions in diagnostics.
        event(["type": "streamingBackpressure", "reason": reason.rawValue,
               "queuedBytes": queuedBytes, "bytesSent": bytesSent])
        event(["type": "streamingHealth", "health": "unstable",
               "message": "The connection cannot keep up. Reconnecting the livestream; local recording can continue."])
        received(code: "Local.QueuePressure", failed: true, token: token, attempt: attempt)
    }

    private func received(code: String, failed: Bool, token: Int, attempt: Int) {
        guard desired, token == generation, attempt == connectionEpoch else { return }
        let closed = ["NetConnection.Connect.Closed", "NetConnection.Connect.Failed",
                      "NetConnection.Connect.NetworkChange", "NetStream.Connect.Closed",
                      "NetStream.Connect.Failed", "NetStream.Publish.BadName"]
        guard failed || closed.contains(code) else { return }
        if state == "connecting" || state == "reconnecting" {
            // HaishinKit yields post-publish protocol errors without necessarily
            // changing readyState. Do not lose them while optional setup awaits.
            setupTransportFailed = true
            return
        }
        guard state == "live", reconnect == nil else { return }
        state = "reconnecting"
        emitState()
        reconnect = Task { [weak self] in
            guard let self else { return }
            await self.reconnectAfterLoss(token: token)
        }
    }

    private func reconnectAfterLoss(token: Int) async {
        // A queued old reconnect can run after explicit stop and a new start.
        // Never detach resources before checking the request's generation.
        guard desired, token == generation, !Task.isCancelled else { return }
        await closeTransport()
        do { try await connectWithRetries(token: token) }
        catch {
            if token == generation {
                desired = false
                configuration = nil
            }
        }
        if token == generation { reconnect = nil }
    }

    private func closeTransport() async {
        // Detach this generation's resources BEFORE the first suspension. A new
        // start may run while old overlay teardown awaits MainActor/WebKit.
        let previousConnectionWatch = connectionWatch
        let previousStreamWatch = streamWatch
        let previousStream = stream
        let previousConnection = connection
        let previousOverlay = overlay
        connectionWatch = nil; streamWatch = nil; stream = nil; connection = nil
        connectionEpoch += 1
        previousConnectionWatch?.cancel(); previousStreamWatch?.cancel()
        try? await previousOverlay?.setLive(false)
        if let previousStream { _ = try? await previousStream.close() }
        if let previousConnection { try? await previousConnection.close() }
    }

    private func emitState() {
        event(["type": "streamingState", "streaming": state == "live", "streamState": state,
               "streamReconnectAttempt": retry, "streamingSupported": true,
               "physicalValidationComplete": false])
    }
}

/// Uses actual upstream network-monitor counters and the upstream adaptive-rate
/// algorithm. No transfer speed, socket throughput, or connection health is fabricated.
private actor StreamingNetworkStrategy: StreamBitRateStrategy {
    nonisolated let mamimumVideoBitRate: Int
    nonisolated let mamimumAudioBitRate = 160_000
    private let adaptive: StreamVideoAdaptiveBitRateStrategy
    private let event: ([String: Any]) -> Void
    private let congested: (StreamingBackpressurePolicy.Reason, Int, Int) -> Void
    private var pressure = StreamingBackpressurePolicy()

    init(maximum: Int, event: @escaping ([String: Any]) -> Void,
         congested: @escaping (StreamingBackpressurePolicy.Reason, Int, Int) -> Void) {
        mamimumVideoBitRate = maximum
        adaptive = StreamVideoAdaptiveBitRateStrategy(mamimumVideoBitrate: maximum)
        self.event = event
        self.congested = congested
    }

    func adjustBitrate(_ report: NetworkMonitorEvent, stream: some StreamConvertible) async {
        switch report {
        case .status(let statistics), .publishInsufficientBWOccured(let statistics):
            if let reason = pressure.observe(queuedBytes: statistics.currentQueueBytesOut,
                totalBytesOut: statistics.totalBytesOut, now: DispatchTime.now().uptimeNanoseconds) {
                congested(reason, statistics.currentQueueBytesOut, statistics.totalBytesOut)
                return
            }
            await adaptive.adjustBitrate(report, stream: stream)
            let unhealthy: Bool
            if case .publishInsufficientBWOccured = report { unhealthy = true } else { unhealthy = false }
            let settings = await stream.videoSettings
            event(["type": "streamingHealth", "health": unhealthy ? "unstable" : "connected",
                "bytesSent": statistics.totalBytesOut,
                "bytesPerSecond": statistics.currentBytesOutPerSecond,
                "queuedBytes": statistics.currentQueueBytesOut,
                "videoBitrate": settings.bitRate])
        case .reset: await adaptive.adjustBitrate(report, stream: stream)
        }
    }
}
#endif
