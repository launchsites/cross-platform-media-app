import Foundation
import XCTest
@testable import CaptureCore

final class RecoveryTests: XCTestCase {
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
}
