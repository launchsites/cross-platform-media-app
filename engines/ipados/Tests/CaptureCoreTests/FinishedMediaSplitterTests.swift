import AVFoundation
import CryptoKit
import XCTest
@testable import CaptureCore

/// Real AVFoundation fixture/export/decode tests. These require an Apple SDK and
/// have not been executed in the Linux development workspace.
final class FinishedMediaSplitterTests: XCTestCase {
    func testPlayablePartsAreBoundedAndResumeWithoutChangingOriginal() async throws {
        let source = try await fixture()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let original = try Data(contentsOf: source)
        let operation = UUID().uuidString.lowercased(), export = UUID().uuidString.lowercased()
        let job = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FinishedMediaSplits/" + operation, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: job) }
        let args: [String: Any] = ["operationId": operation, "exportId": export,
            "path": source.path, "maxBytes": 1_000_000, "segmentSeconds": 1]
        let splitter = NativeFinishedMediaSplitter(event: { _ in })
        let result = try await splitter.split(arguments: args)
        XCTAssertEqual(result["preservedOriginal"] as? Bool, false)
        let parts = try XCTUnwrap(result["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        var frames = 0
        var hashes: [String] = []
        for part in parts {
            XCTAssertLessThanOrEqual(try XCTUnwrap(part["bytes"] as? Int64), 1_000_000)
            XCTAssertEqual(part["fullDecodeVerified"] as? Bool, true)
            frames += try XCTUnwrap(part["decodedVideoFrames"] as? Int)
            hashes.append(try XCTUnwrap(part["sha256"] as? String))
        }
        XCTAssertEqual(frames, 60, "Keyframe-aligned passthrough must preserve all fixture frames")
        XCTAssertEqual(try Data(contentsOf: source), original)
        let resumed = try await splitter.split(arguments: args)
        XCTAssertEqual((resumed["parts"] as? [[String: Any]])?.compactMap { $0["sha256"] as? String }, hashes)
        // A valid JSON journal can still contain corrupted timing; hashes alone
        // authenticate file bytes, not this claimed timeline metadata.
        let journal = job.appendingPathComponent("Job.json")
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var completed = try XCTUnwrap(value["completed"] as? [[String: Any]])
        completed[0]["start"] = 0.25; value["completed"] = completed
        try JSONSerialization.data(withJSONObject: value).write(to: journal, options: .atomic)
        do { _ = try await splitter.split(arguments: args); XCTFail("Corrupt saved timing must not be published") }
        catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        XCTAssertEqual(try Data(contentsOf: source), original)
        if let path = result["directory"] as? String { try? FileManager.default.removeItem(atPath: path) }
    }

    func testCancellationBeforeStartAndArchiveRejectionKeepOriginal() async throws {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SplitTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Project.mp4")
        try Data("#EXTM3U\nhttps://example.invalid/private".utf8).write(to: file)
        let splitter = NativeFinishedMediaSplitter(event: { _ in })
        let operation = UUID().uuidString
        splitter.cancel(operationId: operation)
        do {
            _ = try await splitter.split(arguments: ["operationId": operation, "exportId": UUID().uuidString,
                "path": file.path, "maxBytes": 1_000_000])
            XCTFail("Pre-start cancellation must be retained")
        } catch { XCTAssertTrue(error.localizedDescription.contains("paused")) }
        do {
            _ = try await splitter.split(arguments: ["operationId": UUID().uuidString, "exportId": UUID().uuidString,
                "path": file.path, "maxBytes": 1_000_000])
            XCTFail("An archive or reference playlist must not be arbitrarily byte-split")
        } catch { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
    }

    private func fixture() async throws -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SplitTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Finished gameplay.mp4")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320, AVVideoHeightKey: 180, AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_000_000, AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<60 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error! }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<180 { for x in 0..<320 {
                let offset = y * rowBytes + x * 4
                base[offset] = UInt8((x + index * 3) % 256)
                base[offset + 1] = UInt8((y + index) % 256)
                base[offset + 2] = UInt8(index * 4); base[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1)); input.markAsFinished()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in writer.finishWriting { c.resume() } }
        XCTAssertEqual(writer.status, .completed)
        // Valid ISO-BMFF padding forces source > provider limit without huge fixtures.
        // This is a legal free box, not arbitrary bytes appended to media packets.
        var size = UInt32(1_100_008).bigEndian
        var padding = withUnsafeBytes(of: &size) { Data($0) }
        padding.append(Data("free".utf8)); padding.append(Data(repeating: 0, count: 1_100_000))
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: padding); try handle.close()
        return file
    }
}
