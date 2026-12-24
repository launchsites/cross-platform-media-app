import AVFoundation
import CryptoKit
import XCTest
@testable import CaptureCore

/// Real system-codec/export fixture. Execution requires the Apple SDK.
final class NativeEditingExporterTests: XCTestCase {
    func testChangedOriginalAndCorruptCheckpointNeverPublishStaleReferences() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let directory = support.appendingPathComponent("EditingTests-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let exportId = UUID().uuidString.lowercased()
        let registry = support.appendingPathComponent("EditingRecovery", isDirectory: true)
        defer {
            try? manager.removeItem(at: directory)
            try? manager.removeItem(at: registry.appendingPathComponent(exportId + ".json"))
            try? manager.removeItem(at: registry.appendingPathComponent(exportId + ".json.lock"))
        }
        let original = try await fixture(in: directory)
        let originalBytes = try Data(contentsOf: original)
        var mutationError: Error?
        var replaced = false
        var recoveredRecordings = 0
        let exporter = NativeEditingExporter(rootDirectory: directory.appendingPathComponent("Exports")) { event in
            if event["phase"] as? String == "Recovered recording" { recoveredRecordings += 1 }
            if event["phase"] as? String == "Recording prepared", !replaced {
                do {
                    var changed = originalBytes
                    changed[changed.count - 1] ^= 1
                    try changed.write(to: original, options: .atomic)
                    replaced = true
                } catch { mutationError = error }
            }
        }
        let arguments: [String: Any] = ["operationId": UUID().uuidString, "exportId": exportId,
            "folderName": "Editing export", "recordings": [["id": UUID().uuidString,
                "creatorDisplayName": "Creator", "startUtc": "2026-01-01T00:00:00Z",
                "segments": [["sequence": 0, "path": original.path, "closed": true]]], ["id": UUID().uuidString,
                "creatorDisplayName": "Friend", "startUtc": "2026-01-01T00:00:00Z",
                "segments": [["sequence": 0, "path": original.path, "closed": true]]]]]
        do {
            _ = try await exporter.prepare(arguments: arguments)
            XCTFail("An export must not publish stale original hashes")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        XCTAssertNil(mutationError)
        XCTAssertTrue(replaced)
        let journalURL = registry.appendingPathComponent(exportId + ".json")
        var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as? [String: Any])
        XCTAssertEqual(journal["state"] as? String, "interrupted")
        let destination = try XCTUnwrap(journal["target"] as? String)
        XCTAssertFalse(manager.fileExists(atPath: destination))
        XCTAssertEqual((journal["checkpoints"] as? [String: Any])?.count, 2)

        try originalBytes.write(to: original, options: .atomic)
        // A readable journal can refer to another valid exported file while its
        // inventory still authenticates the first one. That checkpoint must be
        // rebuilt instead of silently returning the friend's gameplay twice.
        var checkpoints = try XCTUnwrap(journal["checkpoints"] as? [String: [String: Any]])
        var first = try XCTUnwrap(checkpoints["0"])
        var firstEntry = try XCTUnwrap(first["entry"] as? [String: Any])
        let secondEntry = try XCTUnwrap(checkpoints["1"]?["entry"] as? [String: Any])
        firstEntry["videoFile"] = secondEntry["videoFile"]; first["entry"] = firstEntry
        checkpoints["0"] = first; journal["checkpoints"] = checkpoints
        try JSONSerialization.data(withJSONObject: journal).write(to: journalURL, options: .atomic)
        var resumedArguments = arguments
        resumedArguments["operationId"] = UUID().uuidString
        let result = try await exporter.prepare(arguments: resumedArguments)
        XCTAssertEqual(recoveredRecordings, 1, "Only the unaffected second checkpoint may be reused")
        XCTAssertEqual(result["directory"] as? String, destination)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        let manifest = try XCTUnwrap(result["manifest"] as? [String: Any])
        let recordings = try XCTUnwrap(manifest["recordings"] as? [[String: Any]])
        let movies = try exporter.photoVideos(in: destination)
        XCTAssertEqual(movies.map { $0.lastPathComponent }, recordings.compactMap { $0["videoFile"] as? String })
        XCTAssertEqual(movies.count, 2)
        XCTAssertThrowsError(try exporter.photoVideos(in: directory.path))
        try manager.removeItem(at: movies[0])
        try manager.createSymbolicLink(at: movies[0], withDestinationURL: original)
        XCTAssertThrowsError(try exporter.photoVideos(in: destination))
        let segments = try XCTUnwrap(recordings.first?["segments"] as? [[String: Any]])
        let digest = SHA256.hash(data: originalBytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(segments.first?["sha256"] as? String, digest)
    }

    func testTwoPlayersStartTogetherWithRealBlackLeadIn() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let directory = support.appendingPathComponent("EditingTests-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let original = try await fixture(in: directory)
        let exporter = NativeEditingExporter(rootDirectory: directory.appendingPathComponent("Exports"), event: { _ in })
        let recordings: [[String: Any]] = ["00.000Z", "00.500Z"].enumerated().map { ordinal, time in
            ["id": UUID().uuidString, "creatorDisplayName": "Player \(ordinal)",
             "startUtc": "2026-01-01T00:00:" + time,
             "segments": [["sequence": 0, "path": original.path, "closed": true]]]
        }
        let result = try await exporter.prepare(arguments: ["operationId": UUID().uuidString,
            "exportId": UUID().uuidString, "recordings": recordings])
        let files = try exporter.photoVideos(in: XCTUnwrap(result["directory"] as? String))
        XCTAssertEqual(files.count, 2)
        let movie = AVURLAsset(url: files[1])
        let duration = try await movie.load(.duration)
        XCTAssertEqual(duration.seconds, 1.5, accuracy: 0.04)
        let generator = AVAssetImageGenerator(asset: movie)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        func level(_ frame: Int64) async throws -> UInt8 {
            let image = try await generator.image(at: CMTime(value: frame, timescale: 30)).image
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return try XCTUnwrap(context.data).load(as: UInt8.self)
        }
        let before = try await level(12)
        let after = try await level(36)
        XCTAssertLessThan(before, 12)
        XCTAssertGreaterThan(after, 60)
    }

    func testUnboundedPictureTransformIsRejectedBeforeRendering() async throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let directory = support.appendingPathComponent("EditingTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await fixture(in: directory, transform: CGAffineTransform(scaleX: 10_000, y: 10_000))
        let exporter = NativeEditingExporter(rootDirectory: directory.appendingPathComponent("Exports"), event: { _ in })
        do {
            _ = try await exporter.prepare(arguments: ["operationId": UUID().uuidString,
                "exportId": UUID().uuidString, "recordings": [["id": UUID().uuidString,
                    "creatorDisplayName": "Creator", "startUtc": "2026-01-01T00:00:00Z",
                    "segments": [["sequence": 0, "path": source.path, "closed": true]]]]])
            XCTFail("Untrusted transforms must not create unbounded encoder surfaces")
        } catch { XCTAssertTrue(error.localizedDescription.contains("4K")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testMomentExportKeepsGapsAndBuildsPhotosManifest() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let root = support.appendingPathComponent("MomentsTests-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = try await fixture(in: root)
        let renderer = NativeMomentRenderer(documents: root, support: root)
        let clip: [String: Any] = ["path": source.path, "offsetUs": NSNumber(value: 100000),
                                    "durationUs": NSNumber(value: 500000)]
        let gap: [String: Any] = ["path": NSNull(), "offsetUs": NSNumber(value: 0),
                                   "durationUs": NSNumber(value: 500000)]
        let path = try await renderer.render(["lanes": [
            ["name": "../../invalid", "slices": [gap, clip, gap]],
            ["name": "second", "slices": [clip, gap, clip]]
        ]])
        let exporter = NativeEditingExporter(rootDirectory: root.appendingPathComponent("Exports"), event: { _ in })
        let files = try exporter.photoVideos(in: path)
        XCTAssertEqual(files.map(\.lastPathComponent), ["01 Player 01 Gameplay.mp4", "02 Player 02 Gameplay.mp4"])
        for file in files {
            let movie = try LocalMP4Asset.open(file)
            let pictures = try await movie.loadTracks(withMediaType: .video)
            let sound = try await movie.loadTracks(withMediaType: .audio)
            XCTAssertEqual(pictures.count, 1)
            XCTAssertEqual(sound.count, 1)
            for track in pictures + sound {
                let range = try await track.load(.timeRange)
                XCTAssertEqual(range.start.seconds, 0, accuracy: 0.04)
                XCTAssertEqual(range.end.seconds, 1.5, accuracy: 0.04)
                XCTAssertEqual(range.duration.seconds, 1.5, accuracy: 0.04)
            }
        }
        do {
            _ = try await renderer.render(["lanes": [["slices": [clip]], ["slices": [clip, gap]]]])
            XCTFail("Mismatched timelines must not publish.")
        } catch {}
        let contents = try manager.contentsOfDirectory(atPath: root.appendingPathComponent("Exports").path)
        XCTAssertEqual(contents.count, 1)
        XCTAssertTrue(manager.fileExists(atPath: source.path))
    }

    func testIndependentMomentsKeepDifferentDurationsAndSafeNames() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let root = support.appendingPathComponent("IndependentTests-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = try await fixture(in: root)
        let renderer = NativeMomentRenderer(documents: root, support: root)
        let clip: [String: Any] = ["path": source.path, "offsetUs": NSNumber(value: 100000),
                                   "durationUs": NSNumber(value: 500000)]
        let lanes: [[String: Any]] = [
            ["name": "Clip 3 Alex", "slices": [clip]],
            ["name": "../../unsafe", "slices": [clip, clip, clip]]
        ]
        do {
            _ = try await renderer.render(["independent": true, "lanes": lanes, "voices": [clip]])
            XCTFail("A shared voices track must not be accepted for independent clips.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("shared voices")) }
        let path = try await renderer.render(["independent": true, "lanes": lanes])
        let exporter = NativeEditingExporter(rootDirectory: root.appendingPathComponent("Exports"), event: { _ in })
        let files = try exporter.photoVideos(in: path)
        XCTAssertEqual(files.map(\.lastPathComponent), ["01 Clip 3 Alex Gameplay.mp4", "02 Clip 2 Gameplay.mp4"])
        for (file, expected) in zip(files, [0.5, 1.5]) {
            let movie = try LocalMP4Asset.open(file)
            for type in [AVMediaType.video, .audio] {
                let tracks = try await movie.loadTracks(withMediaType: type)
                let range = try await XCTUnwrap(tracks.first).load(.timeRange)
                XCTAssertEqual(range.duration.seconds, expected, accuracy: 0.04)
            }
        }
    }

    func testIndependentMomentBatchesAreReadableByPhotos() async throws {
        let manager = FileManager.default
        let support = try XCTUnwrap(manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let root = support.appendingPathComponent("BatchTests-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = try await fixture(in: root)
        let renderer = NativeMomentRenderer(documents: root, support: root)
        let clip: [String: Any] = ["path": source.path, "offsetUs": NSNumber(value: 0),
                                   "durationUs": NSNumber(value: 100000)]
        let lane = ["slices": [clip]]
        do {
            _ = try await renderer.render(["independent": true, "lanes": Array(repeating: lane, count: 257)])
            XCTFail("Oversized batches must be rejected before rendering.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("256")) }
        let path = try await renderer.render(["independent": true, "lanes": Array(repeating: lane, count: 33)])
        let exporter = NativeEditingExporter(rootDirectory: root.appendingPathComponent("Exports"), event: { _ in })
        let files = try exporter.photoVideos(in: path)
        XCTAssertEqual(files.count, 33)
        XCTAssertEqual(files.first?.lastPathComponent, "01 Clip 1 Gameplay.mp4")
        XCTAssertEqual(files.last?.lastPathComponent, "01 Clip 33 Gameplay.mp4")
        XCTAssertEqual(files.last?.deletingLastPathComponent().lastPathComponent, "Session02")
    }

    private func fixture(in directory: URL, transform: CGAffineTransform = .identity) async throws -> URL {
        let destination = directory.appendingPathComponent("Original.mp4")
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        XCTAssertTrue(writer.canAdd(input)); writer.add(input)
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<30 {
            while !input.isReadyForMoreMediaData {
                XCTAssertEqual(writer.status, .writing)
                if writer.status != .writing { throw try XCTUnwrap(writer.error) }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let pointer = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
            memset(pointer, Int32(index * 7), CVPixelBufferGetBytesPerRow(pixels) * 64)
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1)); input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
        return destination
    }
}
