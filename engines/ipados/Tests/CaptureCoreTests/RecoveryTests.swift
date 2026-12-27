import Foundation
import XCTest
@testable import CaptureCore

final class RecoveryTests: XCTestCase {
    func testSmallInitialAudioOffsetOnlyAtStart() {
        for exported in [true, false] {
            XCTAssertTrue(FragmentStore.coversAudio(start: 0.001417, end: 300, expected: 300, finalPart: false, exported: exported, firstPart: true))
            XCTAssertFalse(FragmentStore.coversAudio(start: 0.001417, end: 300, expected: 300, finalPart: false, exported: exported))
            XCTAssertFalse(FragmentStore.coversAudio(start: 0.006, end: 300, expected: 300, finalPart: false, exported: exported, firstPart: true))
            XCTAssertFalse(FragmentStore.coversAudio(start: 0.001417, end: 299, expected: 300, finalPart: false, exported: exported, firstPart: true))
        }
    }

    func testPassthroughRoundingAtFiveMinuteJoin() {
        let expected = 600.0333333333333 - 300.0316666666667
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: 300, expected: expected, finalPart: false))
        XCTAssertTrue(FragmentStore.coversAudio(start: 0, end: 300, expected: expected, finalPart: false, exported: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: 299.999, expected: expected, finalPart: false, exported: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0.001, end: expected, expected: expected, finalPart: false, exported: true))
    }

    func testUSBStopTailDoesNotRelaxInternalJoinsOrMissingAudio() {
        // 1080p30 UGREEN sample on iPad A16 as reported by AVFoundation.
        let duration = 83.145
        let audioEnd = 83.07066666666667
        XCTAssertTrue(FragmentStore.coversAudio(start: 0, end: audioEnd, expected: duration, finalPart: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: audioEnd, expected: duration, finalPart: false))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0.05, end: duration, expected: duration, finalPart: true))
        for gap in [0.141, 0.351, 0.419, 0.456] {
            XCTAssertTrue(FragmentStore.coversAudio(start: 0, end: duration - gap, expected: duration, finalPart: true))
            XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: duration - gap, expected: duration, finalPart: false))
        }
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: duration - 0.501, expected: duration, finalPart: true))
        XCTAssertTrue(FragmentStore.coversAudio(start: 0, end: duration - 0.501, expected: duration, finalPart: true, exported: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: duration - 0.502, expected: duration, finalPart: true, exported: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: 1.79, expected: 2, finalPart: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: 0, expected: 0.05, finalPart: true))
        XCTAssertFalse(FragmentStore.coversAudio(start: 0, end: .nan, expected: duration, finalPart: true))
        XCTAssertTrue(FragmentStore.coversAudio(start: 0, end: duration, expected: duration, finalPart: false))
    }


    func testOnlyFlushedBytesAreKeptAndOriginalContentIsNotDeleted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Part001.fragmented.mp4.partial")
        try Data([1, 2, 3, 4, 5]).write(to: source)
        let journal: [String: Any] = ["schemaVersion": 1, "file": source.lastPathComponent,
                                    "committedBytes": 3]
        try JSONSerialization.data(withJSONObject: journal).write(to: source.appendingPathExtension("json"))
        let recovered = try FragmentStore.recover(directory: directory)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(try Data(contentsOf: recovered[0]), Data([1, 2, 3]))
        XCTAssertEqual(try FragmentStore.recover(directory: directory).count, 0)
    }

    func testInterruptedCloseOnlyMovesMatchingJournalOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let closed = directory.appendingPathComponent("Part001.fragmented.mp4")
        let partial = closed.appendingPathExtension("partial")
        let journal = partial.appendingPathExtension("json")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: closed)
        for length in [2, 3] {
            let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "file": partial.lastPathComponent, "committedBytes": length])
            try data.write(to: journal)
            let recovered = try FragmentStore.recover(directory: directory)
            XCTAssertEqual(recovered, length == 3 ? [closed] : [])
            XCTAssertEqual(try Data(contentsOf: closed), bytes)
            XCTAssertEqual(try Data(contentsOf: length == 3 ? closed.appendingPathExtension("json") : journal), data)
        }
        XCTAssertTrue(try FragmentStore.recover(directory: directory).isEmpty)
    }

    func testLinkedPartialCannotTruncateAnotherRecording() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.mp4")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: target)
        let source = directory.appendingPathComponent("Part001.fragmented.mp4.partial")
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "file": source.lastPathComponent,
            "committedBytes": 3]).write(to: source.appendingPathExtension("json"))
        XCTAssertTrue(try FragmentStore.recover(directory: directory).isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }

    func testUntrustedJournalCannotEscapeRecordingDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal: [String: Any] = ["schemaVersion": 1, "file": "../other.mp4.partial",
                                    "committedBytes": 3]
        try JSONSerialization.data(withJSONObject: journal)
            .write(to: directory.appendingPathComponent("attack.partial.json"))
        XCTAssertTrue(try FragmentStore.recover(directory: directory).isEmpty)
    }

    func testJournalAtExactLimitRecoversAndOversizePreservesOriginalAndJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (number, padding) in [(1, 0), (2, 1)] {
            let source = directory.appendingPathComponent("Part00\(number).fragmented.mp4.partial")
            let original = Data([1, 2, 3, 4, 5])
            try original.write(to: source)
            var bytes = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "file": source.lastPathComponent, "committedBytes": 3])
            bytes.append(Data(repeating: 32, count: CapturePolicy.maximumFragmentJournalBytes + padding - bytes.count))
            let journal = source.appendingPathExtension("json")
            try bytes.write(to: journal)
            var failures: [[String: Any]] = []
            let recovered = try FragmentStore.recover(directory: directory) { failures.append($0) }
            if padding == 0 {
                XCTAssertEqual(recovered.count, 1)
                XCTAssertTrue(failures.isEmpty)
                XCTAssertEqual(try Data(contentsOf: recovered[0]), Data([1, 2, 3]))
            } else {
                XCTAssertTrue(recovered.isEmpty)
                XCTAssertEqual(failures.count, 1)
                XCTAssertEqual(failures.first?["type"] as? String, "segmentNeedsRecovery")
                XCTAssertEqual(try Data(contentsOf: source), original)
                XCTAssertEqual(try Data(contentsOf: journal), bytes)
            }
        }
    }

    func testClosedRecoveryRejectsOversizedJournalBeforeNativeRemux() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Part001.fragmented.mp4")
        let original = Data([1, 2, 3, 4, 5])
        let bytes = Data(repeating: 32, count: CapturePolicy.maximumFragmentJournalBytes + 1)
        let journal = source.appendingPathExtension("json")
        try original.write(to: source); try bytes.write(to: journal)
        let refused = expectation(description: "Oversize closed journal explicitly needs recovery")
        FragmentStore.prepareRecovered(directory: directory) { event in
            if event["type"] as? String == "segmentNeedsRecovery" {
                XCTAssertTrue((event["message"] as? String)?.contains("too large") == true)
                refused.fulfill()
            }
        }
        await fulfillment(of: [refused], timeout: 5)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: journal), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testRecoveryRefusesSymlinkJournalWithoutChangingItsTarget() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.json")
        let bytes = Data("{}".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("attack.partial.json"), withDestinationURL: target)
        var failures: [[String: Any]] = []
        XCTAssertTrue(try FragmentStore.recover(directory: directory) { failures.append($0) }.isEmpty)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }
}
