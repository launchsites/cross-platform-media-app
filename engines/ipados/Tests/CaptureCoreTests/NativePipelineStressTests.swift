import AVFoundation
import CryptoKit
import Darwin
import UniformTypeIdentifiers
import XCTest
@testable import CaptureCore

/// Opt-in, measured synthetic native workload. This exercises real codec,
/// FragmentStore and serial finalization code, not AVCapture hardware, Flutter,
/// TDLib or public broadcasting. The extra smoke mode streams only to loopback. Simulator footprint is not an iPad memory allowance.
final class NativePipelineStressTests: XCTestCase {
    func testLiveSizeKeepsAspectAndAvoidsUpscaling() {
        for (w, h, expectedW, expectedH) in [(1920,1080,1280,720), (1280,720,1280,720),
                                            (1440,1080,960,720), (640,480,640,480)] {
            let live = CapturePolicy.liveSize(width: w, height: h)
            XCTAssertEqual(live.width, expectedW)
            XCTAssertEqual(live.height, expectedH)
        }
    }

    func testSustainedProductionFragmentPipeline() async throws {
        let mode = ProcessInfo.processInfo.environment["STUDIO_NATIVE_STRESS"] ?? ""
        guard ["smoke", "smoke60Simple", "smoke60", "30", "60", "endurance30"].contains(mode) else {
            throw XCTSkip("Opt-in measured native stress: STUDIO_NATIVE_STRESS=smoke|smoke60Simple|smoke60|30|60|endurance30")
        }
        let localPort = ProcessInfo.processInfo.environment["STUDIO_TEST_LOOPBACK_PORT"]
        let streaming = localPort == nil ? nil : NativeStreaming { _ in }
        if let localPort {
            guard mode.hasPrefix("smoke"), let port = UInt16(localPort), port >= 1024 else {
                throw XCTSkip("Loopback requires a dedicated smoke run and an unprivileged port")
            }
        }
        let fps: Int32 = ["60", "smoke60", "smoke60Simple"].contains(mode) ? 60 : 30
        let noise = fps == 60 && mode != "smoke60Simple"
        let seconds = mode == "endurance30" ? 7_200 : (mode.hasPrefix("smoke") ? 30 : 300)
        let partSeconds = mode == "endurance30" ? 300 : 10
        let bitrate = fps == 60 ? 24_000_000 : 16_000_000
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = support.appendingPathComponent("NativePipelineStress/" + UUID().uuidString, isDirectory: true)
        let recording = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: recording, withIntermediateDirectories: true)
        let sampler = try StressFootprintSampler(file: root.appendingPathComponent("footprint.jsonl"))
        let events = StressEvents()
        var productionStart: UInt64?
        var producedVideo = 0, producedAudio = 0, lateFrames = 0
        var maximumLateness: UInt64 = 0, generatorSetupNanos: UInt64 = 0
        var generationNanos: UInt64 = 0, maximumGenerationNanos: UInt64 = 0
        var appendNanos: UInt64 = 0, maximumAppendNanos: UInt64 = 0
        var poolWaitNanos: UInt64 = 0, poolWaitEvents = 0
        var maximumPoolWaitNanos: UInt64 = 0, poolWaitFrames = 0
        var passed = false
        defer {
            sampler.stop()
            if !passed {
                var failure: [String: Any] = ["mode": mode, "passed": false, "footprint": sampler.summary,
                    "failure": events.failure ?? "See XCTest error", "generatedEvidencePath": root.path,
                    "callbacks": events.callbackReports, "callbackCount": events.callbackCount,
                    "callbackReportsTruncated": events.callbackCount > events.callbackReports.count,
                    "maximumFragmentBytes": events.maximumFragment, "emittedMediaBytes": events.totalMediaBytes,
                    "maximumFinalizationBacklog": events.maximumBacklog]
                var producer: [String: Any] = [:]
                producer["width"] = 1920
                producer["height"] = 1080
                producer["frameRate"] = fps
                producer["targetVideoBitrate"] = bitrate
                producer["producedVideoFrames"] = producedVideo
                producer["producedAudioChunks"] = producedAudio
                producer["producedVideoSeconds"] = Double(producedVideo) / Double(fps)
                producer["wallSeconds"] = productionStart.map { Double(DispatchTime.now().uptimeNanoseconds - $0) / 1e9 } ?? 0
                producer["lateFrames"] = lateFrames
                producer["maximumLatenessSeconds"] = Double(maximumLateness) / 1e9
                producer["generatorSetupSeconds"] = Double(generatorSetupNanos) / 1e9
                producer["totalGenerationSeconds"] = Double(generationNanos) / 1e9
                producer["maximumGenerationMilliseconds"] = Double(maximumGenerationNanos) / 1e6
                producer["totalAppendSeconds"] = Double(appendNanos) / 1e9
                producer["maximumAppendMilliseconds"] = Double(maximumAppendNanos) / 1e6
                producer["pixelPoolRetryCount"] = poolWaitEvents
                producer["pixelPoolWaitFrames"] = poolWaitFrames
                producer["pixelPoolWaitSeconds"] = Double(poolWaitNanos) / 1e9
                producer["maximumPixelPoolWaitMilliseconds"] = Double(maximumPoolWaitNanos) / 1e6
                failure["producer"] = producer
                if let bytes = try? JSONSerialization.data(withJSONObject: failure, options: [.prettyPrinted, .sortedKeys]) {
                    try? bytes.write(to: root.appendingPathComponent("StressFailure.json"), options: .atomic)
                    let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: UTType.json.identifier)
                    attachment.name = "StressFailure.json"; attachment.lifetime = .keepAlways; add(attachment)
                }
                if let bytes = try? Data(contentsOf: sampler.file) {
                    let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: UTType.plainText.identifier)
                    attachment.name = "footprint.jsonl"; attachment.lifetime = .keepAlways; add(attachment)
                }
                print("Generated native stress failure evidence preserved at \(root.path)")
            }
        }
        sampler.start()
        sampler.phase("baseline")
        try await Task.sleep(nanoseconds: 20_000_000_000)
        try require(sampler.healthy, "Actual target-process footprint sampling unavailable")
        let store = FragmentStore(directory: recording, duration: Double(partSeconds), requiresAudio: true) { events.record($0) }
        let writer = CaptureWriterConfiguration.makeWriter()
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let delegate = StressDelegate(store: store, events: events)
        writer.delegate = delegate
        let settings = try CaptureWriterConfiguration.videoSettings(width: 1920, height: 1080,
            frameRate: Double(fps), bitrate: bitrate)
        try require(writer.canApply(outputSettings: settings, forMediaType: .video),
                    "Native encoder does not support the required recording rate ceiling")
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: CaptureWriterConfiguration.audioSettings())
        video.expectsMediaDataInRealTime = true
        audio.expectsMediaDataInRealTime = true
        try require(writer.canAdd(video) && writer.canAdd(audio), "Native H264/AAC encoder unavailable")
        writer.add(video); writer.add(audio)
        let generatorSetupStart = DispatchTime.now().uptimeNanoseconds
        let generator = try StressSampleGenerator(fps: fps, hardEntropy: noise)
        generatorSetupNanos = DispatchTime.now().uptimeNanoseconds - generatorSetupStart
        if let localPort {
            let live = CapturePolicy.liveSize(width: 1920, height: 1080)
            try await streaming?.start(endpoint: "rtmp://127.0.0.1:\(localPort)/live",
                streamKey: "generated", width: live.width, height: live.height, frameRate: Double(fps), audioEnabled: true)
        }
        defer { if !passed, let streaming { Task { await streaming.stop() } } }
        try require(writer.startWriting(), "Native writer failed to start")
        writer.startSession(atSourceTime: .zero)
        sampler.phase("recording")
        let start = DispatchTime.now().uptimeNanoseconds
        productionStart = start
        for index in 0..<(seconds * Int(fps)) {
            try Task.checkCancellation()
            let deadline = start + UInt64(index) * 1_000_000_000 / UInt64(fps)
            let now = DispatchTime.now().uptimeNanoseconds
            try require(now <= deadline || now - deadline <= 5_000_000_000,
                        "Fixture producer fell more than5s behind its intended cadence")
            if deadline > now { try await Task.sleep(nanoseconds: deadline - now) }
            else if now - deadline > 1_000_000_000 / UInt64(fps) {
                lateFrames += 1; maximumLateness = max(maximumLateness, now - deadline)
            }
            let waitStart = DispatchTime.now().uptimeNanoseconds
            while !video.isReadyForMoreMediaData || !audio.isReadyForMoreMediaData {
                try require(writer.status == .writing && events.failure == nil, "Native writer stopped while waiting")
                try require(DispatchTime.now().uptimeNanoseconds - waitStart < 500_000_000, "Writer backpressure exceeded fixture safety bound")
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var pendingSamples: (video: CMSampleBuffer, audio: CMSampleBuffer)?
            let poolStart = DispatchTime.now().uptimeNanoseconds
            let previousPoolWait = poolWaitNanos
            while pendingSamples == nil {
                let generationStart = DispatchTime.now().uptimeNanoseconds
                do {
                    pendingSamples = try autoreleasepool { try generator.samples(index: index) }
                } catch is StressPoolBusy {
                    poolWaitEvents += 1
                    try require(DispatchTime.now().uptimeNanoseconds - poolStart < 500_000_000,
                                "Bounded pixel pool did not become available within500ms")
                    let wait = DispatchTime.now().uptimeNanoseconds
                    try await Task.sleep(nanoseconds: 2_000_000)
                    poolWaitNanos += DispatchTime.now().uptimeNanoseconds - wait
                    continue
                }
                let generated = DispatchTime.now().uptimeNanoseconds
                let cost = generated - generationStart
                generationNanos += cost; maximumGenerationNanos = max(maximumGenerationNanos, cost)
            }
            let framePoolWait = poolWaitNanos - previousPoolWait
            maximumPoolWaitNanos = max(maximumPoolWaitNanos, framePoolWait)
            if framePoolWait > 0 { poolWaitFrames += 1 }
            try autoreleasepool {
                let samples = try XCTUnwrap(pendingSamples)
                let generated = DispatchTime.now().uptimeNanoseconds
                streaming?.submit(sampleBuffer: samples.video, mediaType: .video)
                streaming?.submit(sampleBuffer: samples.audio, mediaType: .audio)
                try require(video.append(samples.video), "Native video append failed")
                producedVideo += 1
                try require(audio.append(samples.audio), "Native audio append failed")
                producedAudio += 1
                let appended = DispatchTime.now().uptimeNanoseconds - generated
                appendNanos += appended; maximumAppendNanos = max(maximumAppendNanos, appended)
            }
            pendingSamples = nil
            try require(events.failure == nil, events.failure ?? "Native finalization failed")
            // Fixture safety budget only, never a claimed physical-device limit.
            try require(sampler.currentFootprint < 768 * 1_048_576, "Fixture exceeded its conservative 768MiB process safety budget")
            if index % Int(fps) == 0 {
                let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
                let reserve = streaming == nil ? 10 : 1
                try require(capacity > reserve * 1_073_741_824, "Insufficient fixture disk headroom")
            }
        }
        let productionWallSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        try require(productionWallSeconds <= Double(seconds) + 5, "Fixture did not finish within its5s producer-lag allowance")
        video.markAsFinished(); audio.markAsFinished()
        sampler.phase("drain")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        try require(writer.status == .completed, "Native writer did not complete")
        if let streaming {
            let state = await streaming.snapshot()
            print("Loopback stream results", state)
            await streaming.stop()
            try require(state["streaming"] as? Bool == true, "Loopback stopped early")
        }
        let expectedParts = store.finish()
        let drainStart = DispatchTime.now().uptimeNanoseconds
        while events.ready.count < expectedParts && events.failure == nil {
            try require(DispatchTime.now().uptimeNanoseconds - drainStart < 120_000_000_000, "Serial finalizer did not drain within120s")
            try require(sampler.maximumFootprint < 768 * 1_048_576, "Fixture process exceeded768MiB during drain")
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(events.failure == nil && expectedParts == seconds / partSeconds, events.failure ?? "Wrong logical part count")
        sampler.phase("decode-and-hash")
        var decodedFrames = 0
        var visibleAudioSamples = 0
        let rateMeter = StressVideoRateMeter(frameRate: fps, limit: Int64(bitrate) * 3 / 8)
        var measurements: [[String: Any]] = []
        for part in events.ready.sorted(by: { ($0["sequence"] as? Int ?? 0) < ($1["sequence"] as? Int ?? 0) }) {
            let file = URL(fileURLWithPath: try XCTUnwrap(part["path"] as? String))
            let partStart = try XCTUnwrap(part["startSeconds"] as? Double)
            let partEnd = try XCTUnwrap(part["endSeconds"] as? Double)
            let counts = try await validateOnline(file, start: partStart, duration: partEnd - partStart,
                fps: fps, sampler: sampler, rateMeter: rateMeter)
            decodedFrames += counts.video; visibleAudioSamples += counts.audio
            measurements.append(["file": file.lastPathComponent, "bytes": try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0,
                "sha256": try hash(file, sampler: sampler), "videoFrames": counts.video, "visibleAudioSamples": counts.audio])
        }
        try require(decodedFrames == seconds * Int(fps), "Lost or repeated stress video frames")
        try require(abs(visibleAudioSamples - seconds * 48_000) <= expectedParts * 2, "Incomplete stress audio presentation")
        var originals: [[String: Any]] = []
        for file in try manager.contentsOfDirectory(at: recording, includingPropertiesForKeys: [.fileSizeKey])
            where file.lastPathComponent.hasSuffix(".fragmented.mp4") {
            originals.append(["file": file.lastPathComponent, "bytes": try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0,
                              "sha256": try hash(file, sampler: sampler)])
        }
        sampler.phase("cooldown")
        try await Task.sleep(nanoseconds: 30_000_000_000)
        sampler.stop()
        try require(sampler.healthy, "Actual target-process footprint sampling failed")
        try require(sampler.maximumFootprint < 768 * 1_048_576, "Fixture process exceeded its768MiB safety budget")
        let result: [String: Any] = ["schemaVersion": 1, "mode": mode, "liveLoopback": localPort != nil, "executed": true, "passed": true,
            "scope": "Simulator XCTest production-linked native synthetic pipeline; no physical iPad, AVCapture, Flutter, TDLib or RTMP performance claim",
            "width": 1920, "height": 1080, "frameRate": fps, "mediaSeconds": seconds,
            "writerMovieTimeScale": writer.movieTimeScale,
            "preferredFragmentSeconds": CapturePolicy.fragmentSeconds, "logicalPartSeconds": partSeconds,
            "targetVideoBitrate": bitrate, "producedVideoFrames": seconds * Int(fps),
            "decodedVideoFrames": decodedFrames, "visibleAudioSamples": visibleAudioSamples,
            "productionWallSeconds": productionWallSeconds, "lateFrames": lateFrames,
            "lateFrameRatio": Double(lateFrames) / Double(seconds * Int(fps)),
            "effectiveProducerFramesPerSecond": Double(seconds * Int(fps)) / productionWallSeconds,
            "pixelPoolRetryCount": poolWaitEvents, "pixelPoolWaitFrames": poolWaitFrames,
            "pixelPoolWaitSeconds": Double(poolWaitNanos) / 1e9,
            "maximumPixelPoolWaitMilliseconds": Double(maximumPoolWaitNanos) / 1e6,
            "maximumProducerLatenessSeconds": Double(maximumLateness) / 1e9,
            "generatorSetupSeconds": Double(generatorSetupNanos) / 1e9,
            "meanGenerationMilliseconds": Double(generationNanos) / Double(seconds * Int(fps)) / 1e6,
            "maximumGenerationMilliseconds": Double(maximumGenerationNanos) / 1e6,
            "meanAppendMilliseconds": Double(appendNanos) / Double(seconds * Int(fps)) / 1e6,
            "maximumAppendMilliseconds": Double(maximumAppendNanos) / 1e6,
            "maximumFinalizationBacklog": events.maximumBacklog, "maximumFragmentBytes": events.maximumFragment,
            "callbacks": events.callbackReports, "callbackCount": events.callbackCount,
            "callbackReportsTruncated": events.callbackCount > events.callbackReports.count,
            "emittedMediaBytes": events.totalMediaBytes, "actualEmittedMediaBitsPerSecond": Double(events.totalMediaBytes) * 8 / Double(seconds),
            "videoSlidingWindowSeconds": 2, "videoSlidingWindowLimitBytes": rateMeter.limit,
            "maximumVideoSlidingWindowBytes": rateMeter.maximum,
            "compressedVideoSamplesChecked": rateMeter.samples,
            "originals": originals, "parts": measurements, "footprint": sampler.summary,
            "fixtureProducer": "Pool allocation threshold3, NV12 Cbulkfill+20bit barcode, stereo PCM one frame chunk; no full-session arrays",
            "scene": noise ? "fixed4MiB seeded-noise tile, varying-window Cmemcpy per frame, stable barcode overlay" : "simple bulk-fill gray/moving block and barcode",
            "note": "Actual emitted bitrate is measured separately. Synthetic scene is not a measured gaming workload or guaranteed worst-case encoder input. Cooldown intentionally includes the engine's retained last fragment." ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: root.appendingPathComponent("StressMetrics.json"), options: .atomic)
        for (name, content) in [("StressMetrics.json", data), ("footprint.jsonl", try Data(contentsOf: sampler.file))] {
            let attachment = XCTAttachment(data: content, uniformTypeIdentifier: name.hasSuffix("json") ? UTType.json.identifier : UTType.plainText.identifier)
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        withExtendedLifetime((writer, delegate, store, generator)) {}
        passed = true
        // Delete only this unique generated fixture, after originals and all
        // independently opened parts have been hashed/decoded and attached.
        try manager.removeItem(at: root)
    }

    private func validateOnline(_ file: URL, start: Double, duration: Double, fps: Int32,
                                sampler: StressFootprintSampler, rateMeter: StressVideoRateMeter) async throws -> (video: Int, audio: Int) {
        let asset = try LocalMP4Asset.open(file)
        let tracks = try await asset.load(.tracks)
        var frames = 0, samples = 0
        for track in tracks {
            if track.mediaType == .video {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                try require(reader.canAdd(output), "Compressed rate verifier unavailable")
                reader.add(output); try require(reader.startReading(), "Compressed rate verifier failed")
                defer { reader.cancelReading() }
                var finished = false
                while !finished {
                    try require(sampler.maximumFootprint < 768 * 1_048_576, "Fixture exceeded768MiB during rate verification")
                    try autoreleasepool {
                        guard let buffer = output.copyNextSampleBuffer() else { finished = true; return }
                        let count = CMSampleBufferGetNumSamples(buffer)
                        try require(count >= 0 && count <= 2_000_000, "Invalid compressed sample batch")
                        for index in 0..<count {
                            var timing = CMSampleTimingInfo()
                            try require(CMSampleBufferGetSampleTimingInfo(buffer, at: index, timingInfoOut: &timing) == noErr,
                                        "Missing compressed packet timing")
                            // Recording forbids frame reordering. Some native
                            // MP4 readers leave DTS unspecified for these packets.
                            let time = timing.decodeTimeStamp.isNumeric ? timing.decodeTimeStamp : timing.presentationTimeStamp
                            try rateMeter.observe(time: CMTimeAdd(CMTime(seconds: start, preferredTimescale: 6_000_000), time),
                                bytes: CMSampleBufferGetSampleSize(buffer, at: index))
                        }
                    }
                }
                try require(reader.status == .completed, "Compressed rate verifier did not complete")
            }
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = track.mediaType == .video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                : [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            try require(reader.canAdd(output), "Stress decoder unavailable")
            reader.add(output); try require(reader.startReading(), "Stress decoder failed to start")
            defer { reader.cancelReading() }
            var done = false
            while !done {
                try require(sampler.maximumFootprint < 768 * 1_048_576, "Fixture process exceeded768MiB during decode")
                try autoreleasepool {
                    guard let sample = output.copyNextSampleBuffer() else { done = true; return }
                    let count = CMSampleBufferGetNumSamples(sample)
                    if count == 0 { return }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    try require(pts.isFinite, "Stress decoded sample has invalid PTS")
                    if track.mediaType == .video {
                        let pixel = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
                        CVPixelBufferLockBaseAddress(pixel, .readOnly)
                        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
                        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixel, 0)).assumingMemoryBound(to: UInt8.self)
                        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
                        var barcode = 0
                        for bit in 0..<20 where base[60 * stride + 48 + bit * 32 + 16] > 128 { barcode |= 1 << bit }
                        try require(barcode == Int((start * Double(fps)).rounded()) + frames, "Stress video barcode missing/repeated/reordered")
                        try require(abs(pts - Double(frames) / Double(fps)) <= 1.0 / 60_000, "Stress video cadence changed")
                        frames += 1
                    } else {
                        let first = Int((pts * 48_000).rounded())
                        let lower = max(0, -first)
                        let upper = min(count, Int((duration * 48_000).rounded()) - first)
                        if upper > lower {
                            try require(abs(first + lower - samples) <= 2, "Stress audio presentation gap or overlap")
                            samples += upper - lower
                        }
                    }
                }
            }
            try require(reader.status == .completed, "Stress decoder did not fully complete")
        }
        return (frames, samples)
    }

    private func hash(_ file: URL, sampler: StressFootprintSampler) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            try require(sampler.maximumFootprint < 768 * 1_048_576, "Fixture process exceeded768MiB during hashing")
            let finished = try autoreleasepool {
                let data = try handle.read(upToCount: 1_048_576) ?? Data()
                if data.isEmpty { return true }
                digest.update(data: data); return false
            }
            if finished { break }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw StressFailure(message: message) }
    }
}

private struct StressFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
private struct StressPoolBusy: Error {}

/// A bounded online check across part boundaries, independent of muxer headers,
/// AAC packets and the requested encoder dictionary. At most two seconds of
/// packet metadata are held; no encoded payload is retained.
private final class StressVideoRateMeter {
    let limit: Int64
    private let maximumEntries: Int
    private var window: [(time: CMTime, bytes: Int64)] = []
    private var total: Int64 = 0
    private var previous: CMTime?
    private(set) var maximum: Int64 = 0
    private(set) var samples = 0
    init(frameRate: Int32, limit: Int64) { maximumEntries = Int(frameRate) * 2 + 2; self.limit = limit }
    func observe(time: CMTime, bytes: Int) throws {
        guard time.isNumeric, time >= .zero, bytes > 0, previous.map({ time >= $0 }) ?? true else {
            throw StressFailure(message: "Invalid compressed-video timing or payload")
        }
        previous = time
        while let first = window.first, CMTimeCompare(CMTimeSubtract(time, first.time), CMTime(value: 2, timescale: 1)) >= 0 {
            total -= first.bytes; window.removeFirst()
        }
        guard window.count < maximumEntries else { throw StressFailure(message: "Compressed-video window exceeded bounded metadata capacity") }
        window.append((time, Int64(bytes))); total += Int64(bytes); samples += 1
        maximum = max(maximum, total)
        guard total <= limit else { throw StressFailure(message: "Actual compressed video exceeded its requested two-second byte ceiling") }
    }
}

private final class StressSampleGenerator {
    private var pool: CVPixelBufferPool
    private let fps: Int32
    private var audioFormat: CMAudioFormatDescription
    private let noise: Data?
    init(fps: Int32, hardEntropy: Bool) throws {
        self.fps = fps
        var created: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
            kCVPixelBufferWidthKey: 1920, kCVPixelBufferHeightKey: 1080,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created) == kCVReturnSuccess,
            let created else { throw StressFailure(message: "Pixel buffer pool unavailable") }
        pool = created
        var basic = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &basic,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &format) == noErr, let format else { throw StressFailure(message: "PCM format unavailable") }
        audioFormat = format
        noise = hardEntropy ? Self.noiseTile() : nil
    }
    func samples(index: Int) throws -> (video: CMSampleBuffer, audio: CMSampleBuffer) {
        var image: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool,
            [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary, &image)
        if status == kCVReturnWouldExceedAllocationThreshold { throw StressPoolBusy() }
        guard status == kCVReturnSuccess, let image else { throw StressFailure(message: "Pixel pool allocation failed") }
        CVPixelBufferLockBaseAddress(image, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(image, 0)!
        let uv = CVPixelBufferGetBaseAddressOfPlane(image, 1)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        // C bulk fills, not a Swift debug-mode loop over millions of pixels.
        if let noise {
            let length = stride * 1080
            guard length < noise.count else {
                CVPixelBufferUnlockBaseAddress(image, [])
                throw StressFailure(message: "Noise tile smaller than pixel plane")
            }
            let offset = Int((UInt64(index) &* 0x9e3779b97f4a7c15) % UInt64(noise.count - length))
            noise.withUnsafeBytes { bytes in memcpy(y, bytes.baseAddress!.advanced(by: offset), length) }
        } else { memset(y, Int32(32 + index % 160), stride * 1080) }
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * 540)
        for row in 160..<320 { memset(y.advanced(by: row * stride + (index * 7 % 1600)), 210, 256) }
        for bit in 0..<20 {
            let value: Int32 = index & (1 << bit) == 0 ? 16 : 235
            for row in 48..<80 { memset(y.advanced(by: row * stride + 48 + bit * 32), value, 32) }
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
            formatDescriptionOut: &description) == noErr, let description else { throw StressFailure(message: "Video format unavailable") }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
            presentationTimeStamp: CMTime(value: Int64(index), timescale: fps), decodeTimeStamp: .invalid)
        var video: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &video) == noErr,
            let video else { throw StressFailure(message: "Video sample unavailable") }
        let count = Int(48_000 / fps)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: count * 4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 4, flags: 0, blockBufferOut: &block) == noErr,
            let block else { throw StressFailure(message: "PCM sample unavailable") }
        var totalLength = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferAssureBlockMemory(block) == noErr,
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &pointer) == noErr, let pointer else {
            throw StressFailure(message: "PCM storage unavailable")
        }
        pointer.withMemoryRebound(to: Int16.self, capacity: count * 2) { samples in
            for position in 0..<count {
                // Random-access deterministic triangular signal, no session PCM array.
                let phase = (index * count + position) % 96
                let value = Int16((phase < 48 ? phase : 96 - phase) * 700 - 16_000)
                samples[position * 2] = value; samples[position * 2 + 1] = value
            }
        }
        var audioTiming = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: Int64(index * count), timescale: 48_000), decodeTimeStamp: .invalid)
        var size = 4
        var audio: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: audioFormat, sampleCount: count, sampleTimingEntryCount: 1,
            sampleTimingArray: &audioTiming, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &audio) == noErr, let audio else { throw StressFailure(message: "PCM sample construction failed") }
        return (video, audio)
    }
    private static func noiseTile() -> Data {
        var tile = Data(count: 4 * 1_048_576)
        tile.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            var state: UInt64 = 0x57a9d361e02b4c87
            for index in words.indices {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                words[index] = state
            }
        }
        return tile
    }
}

private final class StressDelegate: NSObject, AVAssetWriterDelegate {
    let store: FragmentStore
    let events: StressEvents
    init(store: FragmentStore, events: StressEvents) { self.store = store; self.events = events }
    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        events.fragment(bytes: data.count, type: segmentType, report: segmentReport)
        store.assetWriter(writer, didOutputSegmentData: data, segmentType: segmentType, segmentReport: segmentReport)
    }
}

private final class StressEvents {
    private let lock = NSLock()
    private var storedReady: [[String: Any]] = []
    private var error: String?
    private var closed = 0
    private var backlog = 0
    private var fragmentBytes = 0
    private var mediaBytes: Int64 = 0
    private var reports: [[String: Any]] = []
    private var callbacks = 0
    func record(_ event: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        switch event["type"] as? String {
        case "segmentReady": storedReady.append(event)
        case "segmentClosed": closed += 1
        case "captureFailure", "segmentNeedsRecovery": error = event["message"] as? String ?? "Native stress failed"
        default: break
        }
        backlog = max(backlog, closed - storedReady.count)
    }
    func fragment(bytes: Int, type: AVAssetSegmentType, report: AVAssetSegmentReport?) {
        lock.lock(); defer { lock.unlock() }
        fragmentBytes = max(fragmentBytes, bytes)
        if type != .initialization { mediaBytes += Int64(bytes) }
        callbacks += 1
        if reports.count < 256 {
            reports.append(["callback": callbacks, "bytes": bytes,
                "segmentType": type == .initialization ? "initialization" : "media",
                "trackReportCount": report?.trackReports.count ?? 0,
                "tracks": (report?.trackReports ?? []).prefix(8).map { track -> [String: Any] in
                    var result: [String: Any] = ["trackID": track.trackID, "mediaType": track.mediaType.rawValue,
                        "startValue": track.earliestPresentationTimeStamp.value,
                        "startTimescale": track.earliestPresentationTimeStamp.timescale,
                        "durationValue": track.duration.value, "durationTimescale": track.duration.timescale]
                    if track.earliestPresentationTimeStamp.isNumeric { result["startSeconds"] = track.earliestPresentationTimeStamp.seconds }
                    if track.duration.isNumeric { result["durationSeconds"] = track.duration.seconds }
                    if let first = track.firstVideoSampleInformation {
                        result["firstVideoSample"] = ["ptsValue": first.presentationTimeStamp.value,
                            "ptsTimescale": first.presentationTimeStamp.timescale, "offset": first.offset,
                            "bytes": first.length, "isSync": first.isSyncSample]
                    }
                    return result
                }])
        }
    }
    var ready: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return storedReady }
    var failure: String? { lock.lock(); defer { lock.unlock() }; return error }
    var maximumBacklog: Int { lock.lock(); defer { lock.unlock() }; return backlog }
    var maximumFragment: Int { lock.lock(); defer { lock.unlock() }; return fragmentBytes }
    var totalMediaBytes: Int64 { lock.lock(); defer { lock.unlock() }; return mediaBytes }
    var callbackReports: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return reports }
    var callbackCount: Int { lock.lock(); defer { lock.unlock() }; return callbacks }
}

private final class StressFootprintSampler {
    let file: URL
    private let handle: FileHandle
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "test.native.footprint")
    private var timer: DispatchSourceTimer?
    private var phaseName = "initial"
    private var stats: [String: [String: UInt64]] = [:]
    private var current: UInt64 = 0
    private var successfulSamples = 0
    private var samplingFailures = 0
    private var traceFailures = 0
    private var maximum: UInt64 = 0
    private let sampleOrigin = DispatchTime.now().uptimeNanoseconds
    init(file: URL) throws {
        self.file = file
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw StressFailure(message: "Metrics file unavailable") }
        handle = try FileHandle(forWritingTo: file)
    }
    deinit { stop(); try? handle.close() }
    func phase(_ value: String) { lock.lock(); phaseName = value; lock.unlock(); sample() }
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer; timer.resume()
    }
    func stop() {
        timer?.cancel(); timer = nil; queue.sync {}
        do { try handle.synchronize() }
        catch { lock.lock(); traceFailures += 1; lock.unlock() }
    }
    var currentFootprint: UInt64 { lock.lock(); defer { lock.unlock() }; return current }
    var maximumFootprint: UInt64 { lock.lock(); defer { lock.unlock() }; return maximum }
    var healthy: Bool { lock.lock(); defer { lock.unlock() }; return successfulSamples > 0 && samplingFailures == 0 && traceFailures == 0 }
    var summary: [String: Any] { lock.lock(); defer { lock.unlock() }; return ["pid": getpid(), "processName": ProcessInfo.processInfo.processName, "sampleIntervalMilliseconds": 250, "successfulSamples": successfulSamples, "samplingFailures": samplingFailures, "traceFailures": traceFailures, "maximumFootprintBytes": maximum, "phases": stats] }
    private func sample() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        lock.lock(); defer { lock.unlock() }
        guard status == KERN_SUCCESS else { samplingFailures += 1; return }
        successfulSamples += 1
        current = info.phys_footprint
        maximum = max(maximum, max(current, UInt64(max(0, info.ledger_phys_footprint_peak))))
        let seconds = (DispatchTime.now().uptimeNanoseconds - sampleOrigin) / 1_000_000_000
        let bin = phaseName + "." + String(seconds / 10)
        var value = stats[bin] ?? ["samples": 0, "sumBytes": 0, "firstBytes": current, "minimumBytes": current, "maximumBytes": 0]
        value["samples", default: 0] += 1; value["sumBytes", default: 0] += current
        value["lastBytes"] = current; value["maximumBytes"] = max(value["maximumBytes"] ?? 0, current)
        value["minimumBytes"] = min(value["minimumBytes"] ?? current, current)
        stats[bin] = value
        let entry: [String: Any] = ["elapsedSeconds": seconds,
            "elapsedNanoseconds": DispatchTime.now().uptimeNanoseconds - sampleOrigin, "phase": phaseName,
            "physFootprintBytes": current, "residentBytes": info.resident_size,
            "residentPeakBytes": info.resident_size_peak,
            "lifetimeFootprintPeakBytes": info.ledger_phys_footprint_peak,
            "compressedBytes": info.compressed]
        do {
            var bytes = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            bytes.append(10); try handle.write(contentsOf: bytes)
        } catch { traceFailures += 1 }
    }
}
