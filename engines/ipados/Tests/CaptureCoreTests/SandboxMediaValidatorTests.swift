import AVFoundation
import Foundation
import XCTest
@testable import CaptureCore

final class SandboxMediaValidatorTests: XCTestCase {
    func testRealH264TrackCountAndTransformFactsDoNotInventVideoPresentation() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let root = support.appendingPathComponent("VideoPresentation-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for (name, count, transform) in [
            ("identity", 1, CGAffineTransform.identity),
            ("padded", 1, CGAffineTransform.identity),
            ("rotated", 1, CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 48, ty: 0)),
            ("multiple", 2, CGAffineTransform.identity),
            ("anamorphic", 1, CGAffineTransform.identity),
            ("cropped", 1, CGAffineTransform.identity)
        ] {
            let file = try await fixture(root.appendingPathComponent(name + ".mp4"),
                trackCount: count, transform: transform, geometry: name)
            let original = try Data(contentsOf: file)
            let facts = try await SandboxMediaValidator.validate(path: file.path)
            XCTAssertEqual(facts["playable"] as? Bool, true)
            XCTAssertEqual(facts["videoCodec"] as? String, "h264")
            XCTAssertEqual(facts["videoTrackCount"] as? Int, count)
            XCTAssertEqual(facts["identityVideoTransform"] as? Bool, name != "rotated")
            XCTAssertEqual(facts["identityVideoGeometry"] as? Bool, name != "anamorphic" && name != "cropped")
            if name != "anamorphic" && name != "cropped" {
                XCTAssertEqual(facts["width"] as? Int, 64)
                XCTAssertEqual(facts["height"] as? Int, name == "padded" ? 36 : 48)
            }
            XCTAssertEqual(facts["audioTrackCount"] as? Int, 0)
            XCTAssertEqual(facts["fullDecodeVerified"] as? Bool, false)
            XCTAssertEqual(try Data(contentsOf: file), original)
            if name == "identity" {
                let cancelled = Task {
                    while !Task.isCancelled { await Task.yield() }
                    return try await SandboxMediaValidator.validate(path: file.path)
                }
                cancelled.cancel()
                do { _ = try await cancelled.value; XCTFail("Cancellation must not become valid metadata") }
                catch is CancellationError { }
                catch { XCTFail("Expected cancellation, not a media format error: \(error)") }
            }
        }
    }

    private func fixture(_ destination: URL, trackCount: Int,
                         transform: CGAffineTransform, geometry: String) async throws -> URL {
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let height = geometry == "padded" ? 36 : 48
        var inputs: [(AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor)] = []
        for _ in 0..<trackCount {
            var settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]]
            if geometry == "anamorphic" {
                settings[AVVideoPixelAspectRatioKey] = [AVVideoPixelAspectRatioHorizontalSpacingKey: 2,
                    AVVideoPixelAspectRatioVerticalSpacingKey: 1]
            }
            if geometry == "cropped" {
                settings[AVVideoCleanApertureKey] = [AVVideoCleanApertureWidthKey: 48,
                    AVVideoCleanApertureHeightKey: 32, AVVideoCleanApertureHorizontalOffsetKey: 1,
                    AVVideoCleanApertureVerticalOffsetKey: 0]
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.transform = transform
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: height])
            XCTAssertTrue(writer.canAdd(input)); writer.add(input)
            inputs.append((input, adaptor))
        }
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for frame in 0..<3 {
            for (input, adaptor) in inputs {
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw try XCTUnwrap(writer.error) }
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                var buffer: CVPixelBuffer?
                XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer), kCVReturnSuccess)
                let pixels = try XCTUnwrap(buffer)
                CVPixelBufferLockBaseAddress(pixels, [])
                memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), Int32(frame * 30),
                    CVPixelBufferGetBytesPerRow(pixels) * height)
                CVPixelBufferUnlockBaseAddress(pixels, [])
                XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 3)))
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        for (input, _) in inputs { input.markAsFinished() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
        return destination
    }

    func testPathTraversalIsRejectedBeforeAccess() throws {
        XCTAssertThrowsError(try SandboxMediaValidator.safeURL(path: "/tmp/../outside.mp4",
            allowedRoots: [URL(fileURLWithPath: "/tmp")]))
    }

    func testSymlinkInsideRootIsRejectedEvenWhenItPointsInsideRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("video.mp4")
        try Data([1]).write(to: original)
        let link = root.appendingPathComponent("linked.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        XCTAssertThrowsError(try SandboxMediaValidator.safeURL(path: link.path, allowedRoots: [root]))
    }

    func testDirectorySymlinkToAllowedRootIsRejected() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data([1]).write(to: root.appendingPathComponent("video.mp4"))
        let link = parent.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertThrowsError(try SandboxMediaValidator.safeURL(path: link.appendingPathComponent("video.mp4").path,
            allowedRoots: [root]))
    }

    func testRegularLocalFileCanProceedToMediaParsing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("video.mp4")
        try Data([1]).write(to: file)
        XCTAssertEqual(try SandboxMediaValidator.safeURL(path: file.path, allowedRoots: [root]),
            file.resolvingSymlinksInPath())
    }
}
