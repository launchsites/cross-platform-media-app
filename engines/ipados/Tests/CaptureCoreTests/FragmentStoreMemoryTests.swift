import AVFoundation
import XCTest
@testable import CaptureCore

final class FragmentStoreMemoryTests: XCTestCase {
    func testExactCallbackLimitsProceedToNormalProcessing() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var events: [[String: Any]] = []
        let store = FragmentStore(directory: directory, duration: 10, requiresAudio: false) { events.append($0) }
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        let initialization = Data(repeating: 0x41, count: CapturePolicy.maximumInitializationBytes)
        store.assetWriter(writer, didOutputSegmentData: initialization, segmentType: .initialization, segmentReport: nil)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("initialization.mp4")), initialization)
        XCTAssertTrue(events.isEmpty)
        store.assetWriter(writer, didOutputSegmentData: Data(repeating: 0x42, count: CapturePolicy.maximumFragmentBytes),
                          segmentType: .separable, segmentReport: nil)
        XCTAssertEqual(events.count, 1)
        // This is intentionally not a codec fixture. At the exact size boundary
        // the callback must reach the existing strict report validator.
        XCTAssertTrue((events.first?["message"] as? String)?.contains("No video timing report") == true)
    }

    func testOversizedInitializationStopsOnceAndPreservesExistingFiles() throws {
        try checkRefusal(type: .initialization, bytes: CapturePolicy.maximumInitializationBytes + 1)
    }

    func testOversizedMediaStopsOnceBeforeParsingOrChangingJournal() throws {
        try checkRefusal(type: .separable, bytes: CapturePolicy.maximumFragmentBytes + 1)
    }

    private func checkRefusal(type: AVAssetSegmentType, bytes: Int) throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("Part001.fragmented.mp4.partial")
        let journal = original.appendingPathExtension("json")
        let initialization = directory.appendingPathComponent("initialization.mp4")
        let originalBytes = Data("existing generated original".utf8)
        let journalBytes = Data("existing committed journal".utf8)
        let initializationBytes = Data("existing generated initialization".utf8)
        try originalBytes.write(to: original)
        try journalBytes.write(to: journal)
        try initializationBytes.write(to: initialization)
        var events: [[String: Any]] = []
        let store = FragmentStore(directory: directory, duration: 10, requiresAudio: false) { events.append($0) }
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        store.assetWriter(writer, didOutputSegmentData: Data(repeating: 0x43, count: bytes), segmentType: type, segmentReport: nil)
        // A later callback cannot restart writes or emit repeated failures.
        store.assetWriter(writer, didOutputSegmentData: Data([0x44]), segmentType: .initialization, segmentReport: nil)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?["type"] as? String, "captureFailure")
        XCTAssertTrue((events.first?["message"] as? String)?.contains("safe memory limit") == true)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        XCTAssertEqual(try Data(contentsOf: journal), journalBytes)
        XCTAssertEqual(try Data(contentsOf: initialization), initializationBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 3)
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = root.appendingPathComponent("FragmentMemoryTests/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
