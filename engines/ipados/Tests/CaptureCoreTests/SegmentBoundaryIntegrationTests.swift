import AVFoundation
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import CaptureCore

/// Real native codec/writer/remux/decoder exercise. This does not open capture
/// hardware and does not establish USB compatibility or two-hour stability.
final class SegmentBoundaryIntegrationTests: XCTestCase {
    private let rate: Int32 = 48_000
    private let frames = 180
    private let fps: Int32 = 30
    private let sourceOrigin = CMTime(seconds: 10_000, preferredTimescale: 48_000)

    func testContinuousEncodingPreservesKnownFramesAndAudioAcrossSegments() async throws {
        try await exerciseContinuousEncoding(audioFrames: frames)
    }

    func testUSBAudioStopsFiveFramesEarlyAndClosedJournalCanBeReplayed() async throws {
        try await exerciseContinuousEncoding(audioFrames: frames - 5)
    }

    private func exerciseContinuousEncoding(audioFrames: Int) async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let directory = support.appendingPathComponent("NativeBoundaryTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var passed = false
        let collected = BoundaryEvents()
        var measurements: [[String: Any]] = []
        defer {
            if passed { try? manager.removeItem(at: directory) }
            else {
                let evidence: [String: Any] = ["schemaVersion": 1, "fixturePath": directory.path,
                    "sourceFrames": frames, "sourceFrameRate": fps, "sourceAudioRate": rate,
                    "events": collected.events, "errors": collected.errors, "segments": measurements,
                    "note": "Native failure evidence; no hardware qualification is inferred."]
                if let json = try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]) {
                    let file = directory.appendingPathComponent("BoundaryFailure.json")
                    try? json.write(to: file, options: .atomic)
                    let attachment = XCTAttachment(data: json, uniformTypeIdentifier: UTType.json.identifier)
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                print("Native boundary fixture preserved at \(directory.path)")
            }
        }
        let ready = expectation(description: "Three closed parts pass real MP4 remux validation")
        ready.expectedFulfillmentCount = 3
        ready.assertForOverFulfill = true
        let store = FragmentStore(directory: directory, duration: 2, requiresAudio: true) { event in
            collected.record(event)
            if event["type"] as? String == "segmentReady" { ready.fulfill() }
        }
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.movieTimeScale = rate
        writer.initialSegmentStartTime = .zero
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        let delegate = ReportedFragments(store: store, events: collected)
        writer.delegate = delegate
        defer { withExtendedLifetime(delegate) {} }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000,
                AVVideoMaxKeyFrameIntervalDurationKey: 1, AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 192_000])
        video.expectsMediaDataInRealTime = false
        audio.expectsMediaDataInRealTime = false
        try require(writer.canAdd(video) && writer.canAdd(audio), "Native H.264/AAC inputs unavailable")
        writer.add(video); writer.add(audio)
        try require(writer.startWriting(), writer.error?.localizedDescription ?? "Writer did not start")
        writer.startSession(atSourceTime: .zero)
        let samples = referenceSamples(count: Int(rate) * 6)
        let videoDone = expectation(description: "Known video sequence appended")
        let audioDone = expectation(description: "Continuous PCM sequence appended")
        let videoQueue = DispatchQueue(label: "test.boundary.video")
        let audioQueue = DispatchQueue(label: "test.boundary.audio")
        var videoIndex = 0
        var audioIndex = 0
        var videoFinished = false
        var audioFinished = false
        video.requestMediaDataWhenReady(on: videoQueue) {
            guard !videoFinished else { return }
            do {
                while video.isReadyForMoreMediaData && videoIndex < self.frames {
                    let original = try self.videoSample(index: videoIndex)
                    let normalized = try CaptureTimestampNormalizer.copy(original, origin: self.sourceOrigin)
                    try self.require(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(normalized),
                        CMTime(value: Int64(videoIndex), timescale: self.fps)) == 0,
                        "Large source PTS was not normalized exactly")
                    try self.require(video.append(normalized), writer.error?.localizedDescription ?? "Video append failed")
                    videoIndex += 1
                }
                if videoIndex == self.frames {
                    videoFinished = true; video.markAsFinished(); collected.produced(video: videoIndex)
                    videoDone.fulfill()
                }
            } catch {
                videoFinished = true; video.markAsFinished(); videoDone.fulfill()
                collected.fail(error.localizedDescription)
            }
        }
        audio.requestMediaDataWhenReady(on: audioQueue) {
            guard !audioFinished else { return }
            do {
                while audio.isReadyForMoreMediaData && audioIndex < audioFrames {
                    let original = try self.audioSample(frame: audioIndex, samples: samples)
                    let normalized = try CaptureTimestampNormalizer.copy(original, origin: self.sourceOrigin)
                    try self.require(audio.append(normalized), writer.error?.localizedDescription ?? "Audio append failed")
                    audioIndex += 1
                }
                if audioIndex == audioFrames {
                    audioFinished = true; audio.markAsFinished(); collected.produced(audio: audioIndex)
                    audioDone.fulfill()
                }
            } catch {
                audioFinished = true; audio.markAsFinished(); audioDone.fulfill()
                collected.fail(error.localizedDescription)
            }
        }
        await fulfillment(of: [videoDone, audioDone], timeout: 60)
        let counts = collected.producedCounts
        guard counts.0 == frames, counts.1 == audioFrames, collected.errors.isEmpty else {
            writer.cancelWriting()
            throw BoundaryFailure("Fixture producers did not finish: \(collected.errors)")
        }
        let finished = expectation(description: "One continuous writer finished")
        writer.finishWriting { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 60)
        try require(writer.status == .completed, writer.error?.localizedDescription ?? "Writer failed")
        try require(store.finish() == 3, "Expected three logical two-second parts")
        await fulfillment(of: [ready], timeout: 90)
        try require(collected.errors.isEmpty, "Native segment preparation failed: \(collected.errors)")
        let parts = collected.ready.sorted { ($0["sequence"] as? Int ?? 0) < ($1["sequence"] as? Int ?? 0) }
        try require(parts.count == 3, "Expected three independently playable MP4 outputs")
        var allIndices: [Int] = []
        var traces: [AudioTrace] = []
        var totalAudioSamples = 0
        for part in parts {
            let path = try XCTUnwrap(part["path"] as? String)
            let start = try XCTUnwrap(part["startSeconds"] as? Double)
            let end = try XCTUnwrap(part["endSeconds"] as? Double)
            let asset = try LocalMP4Asset.open(URL(fileURLWithPath: path))
            let videoTrace = try await decodeVideo(asset)
            let audioTrace = try await decodeAudio(asset, presentationDuration: end - start)
            try require(!videoTrace.indices.isEmpty && !audioTrace.values.isEmpty, "An independently opened part is empty")
            try require(abs(videoTrace.firstPTS) <= 1.0 / 60_000, "The MP4 video timeline does not begin at zero")
            try require(videoTrace.maximumPTSError <= 1.0 / 60_000,
                "Video timestamps have a gap or duplicate cadence")
            try require(audioTrace.maximumGap <= 2.0 / Double(rate), "Decoded audio packets have discontinuous timestamps")
            let referenceStart = Int((start * Double(rate)).rounded())
                + Int((audioTrace.firstPTS * Double(rate)).rounded())
            let head = bestMatch(audioTrace.values, windowStart: 4_096, referenceStart: referenceStart, source: samples)
            let tail = bestMatch(audioTrace.values, windowStart: audioTrace.values.count - 5_120,
                referenceStart: referenceStart, source: samples)
            let metrics: [String: Any] = ["sequence": part["sequence"] ?? 0,
                "file": URL(fileURLWithPath: path).lastPathComponent,
                "startSeconds": start, "endSeconds": end,
                "decodedVideoFrames": videoTrace.indices.count, "videoIndices": videoTrace.indices,
                "videoPTSErrorSeconds": videoTrace.maximumPTSError,
                "firstVideoPTS": videoTrace.firstPTS, "lastVideoPTS": videoTrace.lastPTS,
                "decodedAudioSamples": audioTrace.values.count, "rawDecodedAudioSamples": audioTrace.rawSamples,
                "firstAudioPTS": audioTrace.firstPTS, "audioEndPTS": audioTrace.endPTS,
                "audioPacketGapSeconds": audioTrace.maximumGap,
                "headCorrelation": head.correlation, "headReferenceLagSamples": head.lag,
                "tailCorrelation": tail.correlation, "tailReferenceLagSamples": tail.lag]
            measurements.append(metrics)
            try require(head.correlation > 0.95 && tail.correlation > 0.95,
                "Decoded AAC waveform does not match its known source")
            try require(abs(head.lag) <= 48 && abs(tail.lag) <= 48,
                "The decoded waveform is shifted by more than 1 ms from its actual capture PTS")
            allIndices += videoTrace.indices
            totalAudioSamples += audioTrace.values.count
            traces.append(audioTrace)
        }
        try require(allIndices == Array(0..<frames), "Missing, duplicated, reordered or corrupted frame barcodes")
        // Decode the actual PCM and clip only outside the known visible presentation
        // range. Priming/padding outside that range is measured separately, never
        // treated as a permissible gap inside a recording part.
        let expectedSamples = audioFrames * Int(rate / fps)
        let packetRounding = audioFrames == frames ? 6 : 1024
        try require(abs(totalAudioSamples - expectedSamples) <= packetRounding,
                    "Visible decoded audio differs from the captured samples")
        var boundaryMetrics: [[String: Any]] = []
        for index in 1..<traces.count {
            let left = traces[index - 1]
            let right = traces[index]
            let leftStart = try XCTUnwrap(parts[index - 1]["startSeconds"] as? Double)
            let rightStart = try XCTUnwrap(parts[index]["startSeconds"] as? Double)
            let gap = (rightStart + right.firstPTS) - (leftStart + left.endPTS)
            let silence = zeroRunAtBoundary(left.values, right.values)
            let overlap = overlapSignature(left.values, right.values)
            boundaryMetrics.append(["beforeSequence": index + 1,
                "globalAudioGapSamples": gap * Double(rate), "nearZeroBoundarySamples": silence,
                "bestDuplicateOverlapSamples": overlap.frames, "duplicateOverlapRelativeError": overlap.error])
            try require(abs(gap) <= 2.0 / Double(rate), "Audio boundary timestamps exceed two samples")
            try require(silence <= 24, "A boundary contains more than 0.5 ms of unexpected digital silence")
            try require(overlap.error >= 0.02, "A boundary repeats a known audio sample block")
        }
        let metrics: [String: Any] = ["schemaVersion": 1, "sourcePTSSeconds": 10_000,
            "frames": allIndices, "expectedAudioSamples": expectedSamples,
            "decodedAudioSamples": totalAudioSamples, "segments": measurements,
            "boundaries": boundaryMetrics, "scope": "native synthetic fixture; not physical capture qualification"]
        let metricsURL = directory.appendingPathComponent("BoundaryMetrics.json")
        let metricsData = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
        try metricsData.write(to: metricsURL, options: .atomic)
        let report = XCTAttachment(data: metricsData, uniformTypeIdentifier: UTType.json.identifier)
        report.lifetime = .keepAlways
        add(report)
        if audioFrames < frames {
            // Simulate restart with the last export missing and only the
            // original fragmented file and its journal available for remux.
            let last = URL(fileURLWithPath: try XCTUnwrap(parts.last?["path"] as? String))
            try manager.moveItem(at: last, to: directory.appendingPathComponent("before-recovery.mp4"))
            let retry = expectation(description: "Last video remuxed on restart")
            FragmentStore.prepareRecovered(directory: directory) { event in
                if event["type"] as? String == "segmentReady", event["sequence"] as? Int == 3 {
                    retry.fulfill()
                }
                if event["type"] as? String == "segmentNeedsRecovery" {
                    XCTFail("Recovery rejected the closed fixture")
                }
            }
            await fulfillment(of: [retry], timeout: 15)
            let restored = try LocalMP4Asset.open(last)
            let trace = try await decodeVideo(restored)
            XCTAssertEqual(trace.indices, Array(120..<frames))
            let audio = try await decodeAudio(restored, presentationDuration: 2)
            XCTAssertEqual(audio.values.count, expectedSamples - 4 * Int(rate), accuracy: packetRounding)
        }
        passed = true
    }

    private func videoSample(index: Int) throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
        try require(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &image) == kCVReturnSuccess, "Could not allocate test pixels")
        let pixel = try XCTUnwrap(image)
        try require(CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess, "Could not lock test pixels")
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { throw BoundaryFailure("Missing pixel storage") }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<180 {
            for x in 0..<320 {
                var value: UInt8 = 128
                if (20..<80).contains(y) || (100..<160).contains(y), (32..<288).contains(x) {
                    let bit = (x - 32) / 32
                    let on = (index & (1 << bit)) != 0
                    value = (on != (y >= 100)) ? 240 : 16
                }
                let offset = y * stride + x * 4
                bytes[offset] = value; bytes[offset + 1] = value
                bytes[offset + 2] = value; bytes[offset + 3] = 255
            }
        }
        var description: CMVideoFormatDescription?
        try require(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: pixel, formatDescriptionOut: &description) == noErr, "Video format description failed")
        let format = try XCTUnwrap(description)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
            presentationTimeStamp: CMTimeAdd(sourceOrigin, CMTime(value: Int64(index), timescale: fps)),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        try require(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: pixel, formatDescription: format, sampleTiming: &timing,
            sampleBufferOut: &sample) == noErr, "Video sample construction failed")
        return try XCTUnwrap(sample)
    }

    private func referenceSamples(count: Int) -> [Int16] {
        (0..<count).map { index in
            let time = Double(index) / Double(rate)
            let value = 0.45 * sin(2 * Double.pi * 997.3 * time)
                + 0.22 * sin(2 * Double.pi * 271.7 * time)
                + 0.10 * sin(2 * Double.pi * 53.11 * time)
            return Int16((value * 32_767).rounded())
        }
    }

    private func audioSample(frame: Int, samples: [Int16]) throws -> CMSampleBuffer {
        let count = Int(rate / fps)
        var basic = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        try require(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &basic,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description) == noErr, "Audio format creation failed")
        var block: CMBlockBuffer?
        try require(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: count * 2, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block) == noErr,
            "PCM block allocation failed")
        let data = try XCTUnwrap(block)
        let copied = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!.advanced(by: frame * count * 2),
                blockBuffer: data, offsetIntoDestination: 0, dataLength: count * 2)
        }
        try require(copied == noErr, "PCM block copy failed")
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
            presentationTimeStamp: CMTimeAdd(sourceOrigin, CMTime(value: Int64(frame * count), timescale: rate)),
            decodeTimeStamp: .invalid)
        var size = 2
        var sample: CMSampleBuffer?
        try require(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: try XCTUnwrap(description), sampleCount: count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            "PCM sample construction failed")
        return try XCTUnwrap(sample)
    }

    private func decodeVideo(_ asset: AVAsset) async throws -> VideoTrace {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        try require(reader.canAdd(output), "Video decoder cannot read an independent MP4")
        reader.add(output)
        try require(reader.startReading(), "Video decoder did not start")
        var indices: [Int] = []
        var previous: Double?
        var first: Double?
        var maximum: Double = 0
        while let sample = output.copyNextSampleBuffer() {
            // AVAssetReader also emits zero-sample boundary markers. They are
            // not decoded video frames and may carry an invalid timestamp.
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            try require(pts.isFinite, "Decoded video has invalid PTS")
            if let previous { maximum = max(maximum, abs((pts - previous) - 1.0 / Double(fps))) }
            if first == nil { first = pts }
            previous = pts
            let pixel = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            try require(CVPixelBufferGetWidth(pixel) == 320 && CVPixelBufferGetHeight(pixel) == 180,
                "Decoded fixture dimensions changed")
            try require(CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess, "Decoded pixel lock failed")
            let index: Int
            do { index = try decodeBarcode(pixel) }
            catch { CVPixelBufferUnlockBaseAddress(pixel, .readOnly); throw error }
            CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
            indices.append(index)
        }
        try require(reader.status == .completed, reader.error?.localizedDescription ?? "Video decoding failed")
        return VideoTrace(indices: indices, maximumPTSError: maximum, firstPTS: first ?? 0, lastPTS: previous ?? 0)
    }

    private func decodeBarcode(_ pixel: CVPixelBuffer) throws -> Int {
        let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        var index = 0
        for bit in 0..<8 {
            let x = 48 + bit * 32
            let top = Int(data[50 * stride + x * 4])
            let bottom = Int(data[130 * stride + x * 4])
            try require((top < 85 && bottom > 170) || (top > 170 && bottom < 85),
                "Decoded barcode bit/complement is corrupted")
            if top > 170 { index |= 1 << bit }
        }
        return index
    }

    private func decodeAudio(_ asset: AVAsset, presentationDuration: Double) async throws -> AudioTrace {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        try require(reader.canAdd(output), "PCM decoder output unavailable")
        reader.add(output)
        try require(reader.startReading(), "PCM decoder did not start")
        var trace = AudioTrace()
        var expectedPTS: Double?
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let count = CMSampleBufferGetNumSamples(sample)
            if count == 0 { continue }
            try require(pts.isFinite && count > 0 && count <= 1_048_576, "Decoded PCM has invalid timing/count")
            trace.rawSamples += count
            let data = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            try require(CMBlockBufferGetDataLength(data) >= count * 2, "Decoded PCM byte count is invalid")
            var decoded = [Int16](repeating: 0, count: count)
            let status = decoded.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: count * 2, destination: bytes.baseAddress!)
            }
            try require(status == noErr, "Decoded PCM copy failed")
            // Some decoders expose AAC priming/padding around the presentation edit.
            // Account for it with timestamps; never add invented silence or alter an
            // in-range gap. Keep the untrimmed count in the evidence report.
            let lower = min(count, max(0, Int(ceil(-pts * Double(rate) - 0.000_001))))
            let upper = min(count, max(0, Int(floor((presentationDuration - pts) * Double(rate) + 0.000_001))))
            if upper > lower {
                let visiblePTS = pts + Double(lower) / Double(rate)
                if let expectedPTS { trace.maximumGap = max(trace.maximumGap, abs(visiblePTS - expectedPTS)) }
                else { trace.firstPTS = visiblePTS }
                expectedPTS = pts + Double(upper) / Double(rate)
                trace.endPTS = expectedPTS!
                trace.values += decoded[lower..<upper].map { Double($0) / 32_768 }
            }
        }
        try require(reader.status == .completed, reader.error?.localizedDescription ?? "PCM decoding failed")
        return trace
    }

    private func bestMatch(_ actual: [Double], windowStart: Int, referenceStart: Int,
                           source: [Int16]) -> (correlation: Double, lag: Int) {
        let length = 1_024
        guard windowStart >= 0, windowStart + length <= actual.count else { return (0, 0) }
        var best = -Double.infinity
        var bestLag = 0
        for lag in -2_048...2_048 {
            let start = referenceStart + windowStart + lag
            if start < 0 || start + length > source.count { continue }
            var dot: Double = 0, aa: Double = 0, bb: Double = 0
            for index in 0..<length {
                let a = actual[windowStart + index]
                let b = Double(source[start + index]) / 32_768
                dot += a * b; aa += a * a; bb += b * b
            }
            let value = aa > 0 && bb > 0 ? dot / sqrt(aa * bb) : -1
            if value > best { best = value; bestLag = lag }
        }
        return (best.isFinite ? best : 0, bestLag)
    }

    private func zeroRunAtBoundary(_ left: [Double], _ right: [Double]) -> Int {
        let threshold = 1.0 / 32_768
        return left.reversed().prefix(2_048).prefix(while: { abs($0) <= threshold }).count
            + right.prefix(2_048).prefix(while: { abs($0) <= threshold }).count
    }

    private func overlapSignature(_ left: [Double], _ right: [Double]) -> (frames: Int, error: Double) {
        var best = Double.infinity
        var length = 0
        for count in [64, 128, 256, 512, 1_024, 2_048] where left.count >= count && right.count >= count {
            var difference: Double = 0, power: Double = 0
            for index in 0..<count {
                let a = left[left.count - count + index]
                let b = right[index]
                difference += (a - b) * (a - b); power += a * a + b * b
            }
            let error = power > 0 ? sqrt(2 * difference / power) : 0
            if error < best { best = error; length = count }
        }
        return (length, best.isFinite ? best : 0)
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw BoundaryFailure(message) }
    }
    private struct VideoTrace {
        let indices: [Int]; let maximumPTSError: Double; let firstPTS: Double; let lastPTS: Double
    }
    private struct AudioTrace {
        var values: [Double] = []
        var rawSamples = 0
        var firstPTS: Double = 0
        var endPTS: Double = 0
        var maximumGap: Double = 0
    }
    private struct BoundaryFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    private final class ReportedFragments: NSObject, AVAssetWriterDelegate {
        let store: FragmentStore
        let events: BoundaryEvents
        init(store: FragmentStore, events: BoundaryEvents) {
            self.store = store; self.events = events
        }
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                         segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
            events.record(["type": "fixtureFragmentReport", "bytes": data.count,
                "tracks": (segmentReport?.trackReports ?? []).map { report -> [String: Any] in
                    ["mediaType": report.mediaType.rawValue,
                     "startSeconds": report.earliestPresentationTimeStamp.isNumeric
                        ? report.earliestPresentationTimeStamp.seconds as Any : NSNull(),
                     "durationSeconds": report.duration.isNumeric ? report.duration.seconds as Any : NSNull(),
                     "hasVideoSample": report.firstVideoSampleInformation != nil]
                }])
            store.assetWriter(writer, didOutputSegmentData: data,
                segmentType: segmentType, segmentReport: segmentReport)
        }
    }
    private final class BoundaryEvents {
        private let lock = NSLock()
        private var stored: [[String: Any]] = []
        private var failures: [String] = []
        private var video = 0, audio = 0
        func record(_ event: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            stored.append(event)
            if ["captureFailure", "segmentNeedsRecovery"].contains(event["type"] as? String ?? "") {
                failures.append(event["message"] as? String ?? "Native segment failed")
            }
        }
        func fail(_ message: String) { lock.lock(); failures.append(message); lock.unlock() }
        func produced(video: Int? = nil, audio: Int? = nil) {
            lock.lock(); defer { lock.unlock() }
            if let video { self.video = video }
            if let audio { self.audio = audio }
        }
        var producedCounts: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (video, audio) }
        var events: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return stored }
        var errors: [String] { lock.lock(); defer { lock.unlock() }; return failures }
        var ready: [[String: Any]] { events.filter { $0["type"] as? String == "segmentReady" } }
    }
}
