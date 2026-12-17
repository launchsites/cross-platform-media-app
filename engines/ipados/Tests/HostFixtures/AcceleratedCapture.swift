import AVFoundation
import CryptoKit
import Darwin
import Foundation

// The Mac does not have UIKit's display idle timer. The production fragment
// preparation tracker, writer, media validation and finalizer all still run.
enum NativeActivity {
    static func set(_ reason: String, active: Bool) {}
}

private struct FixtureFailure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

private func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw FixtureFailure(message()) }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [[String: Any]] = []
    func add(_ row: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        rows.append(row)
    }
    func snapshot() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return rows
    }
}

@main
struct AcceleratedCapture {
    private static let fps: Int32 = 2
    private static let rate: Int32 = 48_000
    private static let width = 96
    private static let height = 64
    private static let sourceOrigin = CMTime(value: 98_765 * 48_000, timescale: 48_000)
    private static let manager = FileManager.default

    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Fixture failed: \(error.localizedDescription)\n".utf8))
            Darwin.exit(1)
        }
    }

    private static func run() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { throw FixtureFailure("Expected mode and fixture directory") }
        let mode = arguments[1]
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let wall = ContinuousClock.now
        switch mode {
        case "long", "smoke":
            let seconds = mode == "long" ? 7_200 : 24
            let partSeconds = mode == "long" ? 300 : 10
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            let events = Events()
            let parts = try await record(directory: directory, seconds: seconds, partSeconds: partSeconds,
                                         audio: true, crash: false, events: events)
            try require(parts == (seconds + partSeconds - 1) / partSeconds,
                        "Unexpected part count \(parts)")
            let ready = try await awaitReady(events, count: parts)
            let metrics = try await validate(ready, audio: true)
            try require(metrics.video == seconds * Int(fps), "Video frame count differs")
            try require(abs(metrics.audio - seconds * Int(rate)) <= parts * 2, "PCM duration differs")
            print("CLEAN PASS mediaSeconds=\(seconds) parts=\(parts) videoFrames=\(metrics.video) " +
                  "visiblePCMSamples=\(metrics.audio) maxAudioGapSamples=\(metrics.audioGap) " +
                  "retainedBytes=\(try bytes(directory)) wall=\(wall.duration(to: .now))")
        case "crash-write":
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            _ = try await record(directory: directory, seconds: 20, partSeconds: 10,
                                 audio: false, crash: true, events: Events())
            throw FixtureFailure("Crash worker returned unexpectedly")
        case "crash-recover", "rename-recover":
            try await recover(directory: directory, afterMediaRename: mode == "rename-recover")
            print("RECOVERY PASS retainedBytes=\(try bytes(directory)) wall=\(wall.duration(to: .now))")
        default:
            throw FixtureFailure("Unknown fixture mode")
        }
    }

    private static func record(directory: URL, seconds: Int, partSeconds: Int, audio: Bool,
                               crash: Bool, events: Events) async throws -> Int {
        let writer = CaptureWriterConfiguration.makeWriter()
        let store = FragmentStore(directory: directory, duration: Double(partSeconds),
                                  requiresAudio: audio, event: events.add)
        writer.delegate = store
        defer { withExtendedLifetime(store) {} }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 32_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalDurationKey: CapturePolicy.fragmentSeconds,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        try require(writer.canAdd(video), "H.264 input unavailable")
        writer.add(video)
        let audioInput: AVAssetWriterInput?
        let pcm: PCM?
        if audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 40_000,
            ])
            try require(writer.canAdd(input), "AAC input unavailable")
            writer.add(input)
            audioInput = input
            pcm = try PCM()
        } else {
            audioInput = nil
            pcm = nil
        }
        try require(writer.startWriting(), writer.error?.localizedDescription ?? "Writer did not start")
        writer.startSession(atSourceTime: .zero)
        for index in 0..<(seconds * Int(fps)) {
            if index == seconds * Int(fps) / 2, audio {
                // A brief producer stall leaves the media timeline contiguous.
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            try await wait("native writer backpressure", seconds: 15) {
                try require(writer.status == .writing, writer.error?.localizedDescription ?? "Writer stopped")
                return video.isReadyForMoreMediaData && (audioInput?.isReadyForMoreMediaData ?? true)
            }
            try autoreleasepool {
                let sample = try CaptureTimestampNormalizer.copy(videoSample(index), origin: sourceOrigin)
                try require(video.append(sample), writer.error?.localizedDescription ?? "Video append failed")
                if let audioInput, let pcm {
                    let sample = try CaptureTimestampNormalizer.copy(pcm.sample(index), origin: sourceOrigin)
                    try require(audioInput.append(sample), writer.error?.localizedDescription ?? "Audio append failed")
                }
            }
            if index % (Int(fps) * 30) == 0 {
                try require(try bytes(directory) < 330_000_000, "Fixture exceeded its media disk budget")
                try checkEvents(events.snapshot())
            }
        }
        if crash {
            let journal = directory.appendingPathComponent("Part002.fragmented.mp4.partial.json")
            try await wait("a committed fragment before simulated crash", seconds: 15) {
                guard let data = try? Data(contentsOf: journal),
                      let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let end = values["endSeconds"] as? Double else { return false }
                return end >= 12
            }
            print("CRASH WORKER committed journal present; exiting without stop or finish")
            fflush(stdout)
            Darwin._exit(73)
        }
        video.markAsFinished()
        audioInput?.markAsFinished()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        try require(writer.status == .completed, writer.error?.localizedDescription ?? "Writer did not finish")
        return store.finish()
    }

    private static func videoSample(_ index: Int) throws -> CMSampleBuffer {
        var maybePixel: CVPixelBuffer?
        let result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         nil, &maybePixel)
        guard result == kCVReturnSuccess, let pixel = maybePixel else {
            throw FixtureFailure("Pixel buffer creation failed")
        }
        guard CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else {
            throw FixtureFailure("Pixel buffer lock failed")
        }
        if let base = CVPixelBufferGetBaseAddress(pixel) {
            let stride = CVPixelBufferGetBytesPerRow(pixel)
            for row in 0..<height {
                for bit in 0..<16 {
                    let shade: Int32 = index & (1 << bit) == 0 ? 16 : 240
                    memset(base.advanced(by: row * stride + bit * 24), shade, 24)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: pixel, formatDescriptionOut: &format) == noErr, let format else {
            throw FixtureFailure("Video format description failed")
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
            presentationTimeStamp: CMTimeAdd(sourceOrigin, CMTime(value: Int64(index), timescale: fps)),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: pixel, formatDescription: format, sampleTiming: &timing,
                sampleBufferOut: &sample) == noErr, let sample else {
            throw FixtureFailure("Video sample construction failed")
        }
        return sample
    }

    private struct PCM {
        let data: CMBlockBuffer
        let format: CMAudioFormatDescription
        let count = Int(rate / fps)

        init() throws {
            var spec = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
            var format: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &spec,
                    layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                    formatDescriptionOut: &format) == noErr, let format else {
                throw FixtureFailure("PCM format creation failed")
            }
            self.format = format
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                    blockLength: count * 2, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                    offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block) == noErr, let block else {
                throw FixtureFailure("PCM buffer allocation failed")
            }
            data = block
            let wave = (0..<count).map { Int16(10_000 * sin(2 * .pi * 440 * Double($0) / Double(rate))) }
            let copied = wave.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!,
                blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count) }
            try require(copied == noErr, "PCM buffer copy failed")
        }

        func sample(_ index: Int) throws -> CMSampleBuffer {
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
                presentationTimeStamp: CMTimeAdd(sourceOrigin, CMTime(value: Int64(index * count), timescale: rate)),
                decodeTimeStamp: .invalid)
            var size = 2
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
                    formatDescription: format, sampleCount: count, sampleTimingEntryCount: 1,
                    sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                    sampleBufferOut: &sample) == noErr, let sample else {
                throw FixtureFailure("PCM sample construction failed")
            }
            return sample
        }
    }

    private static func wait(_ stage: String, seconds: Double, _ done: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !done() {
            try require(ContinuousClock.now < deadline, "Timed out waiting for \(stage)")
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private static func checkEvents(_ events: [[String: Any]]) throws {
        if let error = events.first(where: {
            ["captureFailure", "segmentNeedsRecovery"].contains($0["type"] as? String ?? "")
        }) {
            throw FixtureFailure("Native event \(error["type"] ?? "") sequence=\(error["sequence"] ?? ""): " +
                                 "\(error["message"] ?? "")")
        }
    }

    private static func awaitReady(_ events: Events, count: Int) async throws -> [[String: Any]] {
        var ready: [[String: Any]] = []
        try await wait("closed MP4 finalization", seconds: 120) {
            let snapshot = events.snapshot()
            try checkEvents(snapshot)
            ready = snapshot.filter { $0["type"] as? String == "segmentReady" }
            return ready.count >= count
        }
        try require(ready.count == count, "Duplicate ready events")
        return ready.sorted { ($0["sequence"] as? Int ?? 0) < ($1["sequence"] as? Int ?? 0) }
    }

    private static func validate(_ parts: [[String: Any]], audio: Bool)
        async throws -> (video: Int, audio: Int, audioGap: Double) {
        var frame = 0
        var pcm = 0
        var maximumAudioGap: Double = 0
        var expectedStart: Double = 0
        for (ordinal, event) in parts.enumerated() {
            guard event["sequence"] as? Int == ordinal + 1, event["shareable"] as? Bool == true,
                  let path = event["path"] as? String, let start = event["startSeconds"] as? Double,
                  let end = event["endSeconds"] as? Double else { throw FixtureFailure("Invalid ready event") }
            try require(abs(start - expectedStart) < 1.0 / 600, "Logical part boundary discontinuity")
            expectedStart = end
            let duration = end - start
            let asset = try LocalMP4Asset.open(URL(fileURLWithPath: path))
            guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw FixtureFailure("Missing video track in part \(ordinal + 1)")
            }
            let startFrame = frame
            let decoder = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: video,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            decoder.add(output)
            try require(decoder.startReading(), decoder.error?.localizedDescription ?? "Video reader did not start")
            while let sample = output.copyNextSampleBuffer() {
                try autoreleasepool {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    let expected = Double(frame - startFrame) / Double(fps)
                    try require(abs(pts - expected) < 1.0 / 600,
                                "Part \(ordinal + 1) video PTS \(pts) differs from \(expected)")
                    guard let pixel = CMSampleBufferGetImageBuffer(sample),
                          CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                        throw FixtureFailure("Missing decoded video frame")
                    }
                    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
                    guard let base = CVPixelBufferGetBaseAddress(pixel) else {
                        throw FixtureFailure("Missing decoded frame storage")
                    }
                    var actual = 0
                    for bit in 0..<16 {
                        let byte = base.load(fromByteOffset: (bit * 6 + 3) * 4, as: UInt8.self)
                        if byte >= 128 { actual |= 1 << bit }
                    }
                    try require(actual == frame, "Part \(ordinal + 1) lost/repeated video at \(frame); got \(actual)")
                    frame += 1
                }
            }
            try require(decoder.status == .completed, decoder.error?.localizedDescription ?? "Video decode failed")
            try require(frame - startFrame == Int((duration * Double(fps)).rounded()),
                        "Part \(ordinal + 1) decoded interval does not match its journal")
            if audio {
                guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                    throw FixtureFailure("Missing audio track in part \(ordinal + 1)")
                }
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                ])
                reader.add(output)
                try require(reader.startReading(), reader.error?.localizedDescription ?? "Audio reader did not start")
                var end: Double?
                var audibleFrames = 0
                while let sample = output.copyNextSampleBuffer() {
                    let first = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    let count = CMSampleBufferGetNumSamples(sample)
                    let next = first + Double(count) / Double(rate)
                    if let end { maximumAudioGap = max(maximumAudioGap, abs(first - end) * Double(rate)) }
                    end = next
                    let firstIndex = Int((max(0, first) * Double(rate)).rounded())
                    let endIndex = Int((min(duration, next) * Double(rate)).rounded())
                    audibleFrames += max(0, endIndex - firstIndex)
                }
                try require(reader.status == .completed, reader.error?.localizedDescription ?? "Audio decode failed")
                try require(abs(audibleFrames - Int((duration * Double(rate)).rounded())) <= 2,
                            "Part \(ordinal + 1) PCM samples \(audibleFrames) differ from expected \(duration * Double(rate))")
                try require(maximumAudioGap <= 2.01, "Audio PTS gap exceeds two samples")
                pcm += audibleFrames
            }
            if (ordinal + 1) % 8 == 0 { print("Verified \(ordinal + 1) independently decoded parts") }
        }
        return (frame, pcm, maximumAudioGap)
    }

    private static func recover(directory: URL, afterMediaRename: Bool) async throws {
        let source = directory.appendingPathComponent("Part002.fragmented.mp4.partial")
        let journal = source.appendingPathExtension("json")
        let journalBytes = try Data(contentsOf: journal)
        let details = try JSONSerialization.jsonObject(with: journalBytes) as? [String: Any]
        let bytes = try Data(contentsOf: source)
        guard let length = details?["committedBytes"] as? Int,
              length > 0, bytes.count >= length else {
            throw FixtureFailure("Crash left fewer bytes than the committed journal")
        }
        let prefix = bytes.prefix(length)
        let hash = SHA256.hash(data: prefix)
        if afterMediaRename {
            // At close the existing flushed media rename can succeed before
            // its journal rename, leaving real committed data in this state.
            if bytes.count > length { try prefix.write(to: source) }
            try manager.moveItem(at: source, to: source.deletingPathExtension())
            let mismatch = directory.appendingPathComponent("byte-mismatch", isDirectory: true)
            try manager.createDirectory(at: mismatch, withIntermediateDirectories: false)
            let differentMedia = mismatch.appendingPathComponent(source.deletingPathExtension().lastPathComponent)
            let differentJournal = mismatch.appendingPathComponent(journal.lastPathComponent)
            let differentBytes = prefix + Data([1])
            try differentBytes.write(to: differentMedia)
            try journalBytes.write(to: differentJournal)
            var errors = 0
            let refused = try FragmentStore.recover(directory: mismatch) { _ in errors += 1 }
            try require(refused.isEmpty && errors == 1, "Mismatched closed media should need recovery")
            let keptMedia = try Data(contentsOf: differentMedia)
            let keptJournal = try Data(contentsOf: differentJournal)
            try require(keptMedia == differentBytes && keptJournal == journalBytes,
                        "Refusal modified mismatched media or its journal")
        } else {
            let file = try FileHandle(forWritingTo: source)
            try file.seekToEnd()
            try file.write(contentsOf: Data([0, 0, 2, 0, 109, 111, 111, 102, 1]))
            try file.close()
        }
        let recovered = try FragmentStore.recover(directory: directory)
        try require(recovered.count == 1, "Expected one committed crash fragment")
        let restored = try Data(contentsOf: recovered[0])
        try require(hash == SHA256.hash(data: restored), "Recovery altered committed fragment bytes")
        let repeated = try FragmentStore.recover(directory: directory)
        try require(repeated.isEmpty, "Recovery was not idempotent")
        let allClosed = try manager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".fragmented.mp4") }
        let events = Events()
        FragmentStore.prepareRecovered(directory: directory, event: events.add)
        let ready = try await awaitReady(events, count: allClosed.count)
        let metrics = try await validate(ready, audio: false)
        print("CRASH verified afterMediaRename=\(afterMediaRename) committedBytes=\(length) " +
              "tornBytesRemoved=\(afterMediaRename ? 0 : bytes.count - length + 9) " +
              "parts=\(ready.count) videoFrames=\(metrics.video)")
    }

    private static func bytes(_ directory: URL) throws -> Int {
        try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { total, child in
                total + (try child.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
    }
}
