import CryptoKit
import Foundation
import XCTest
@testable import CaptureCore

/// Generated checkpoint bytes only; no account, app container or capture session.
final class NativeExportRelocationTests: XCTestCase {
    func testMatchingLegacyRequestResumesSameCheckpointWithoutRewritingIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sourceIdentity = try fixture.identity(fixture.source)
        let outputIdentity = try fixture.identity(fixture.output)
        let checkpoint = try fixture.resume()
        defer { checkpoint.close() }
        XCTAssertEqual(checkpoint.stage.path, fixture.stage.path)
        XCTAssertEqual(checkpoint.target.path, fixture.target.path)
        XCTAssertEqual(try checkpoint.checkpoint(0)?["id"] as? String, fixture.recordingId)
        let after = try fixture.journal()
        for key in ["fingerprint", "nonce", "target", "stage"] {
            XCTAssertEqual(after[key] as? String, fixture.saved[key] as? String, key)
        }
        XCTAssertEqual(after["recordingIds"] as? [String], [fixture.recordingId])
        XCTAssertTrue(NSArray(array: try XCTUnwrap(after["inputs"] as? [[String: Any]])).isEqual(to: fixture.saved["inputs"] as! [[String: Any]]))
        XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.original)
        XCTAssertEqual(try fixture.identity(fixture.source), sourceIdentity)
        XCTAssertEqual(try fixture.identity(fixture.output), outputIdentity)
        XCTAssertEqual(try Data(contentsOf: fixture.output), fixture.outputBytes)
    }

    func testChangedOriginalCannotResumeEvenWithForgedPreviouslyExpectedInputHash() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var changed = fixture.original; changed[changed.count - 1] ^= 1
        try changed.write(to: fixture.source)
        let journal = try Data(contentsOf: fixture.journalURL)
        XCTAssertThrowsError(try fixture.resume())
        try fixture.assertPreserved(journal: journal, source: changed)
    }

    func testForeignOldContainerInputAndChangedDestinationAreRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = try Data(contentsOf: fixture.journalURL)
        XCTAssertThrowsError(try fixture.resume(target: fixture.target.deletingLastPathComponent().appendingPathComponent("Different destination")))
        try fixture.assertPreserved(journal: journal, source: fixture.original)
        var bad = try fixture.journal()
        var inputs = try XCTUnwrap(bad["inputs"] as? [[String: Any]])
        inputs[0]["path"] = fixture.oldContainer.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + "/Library/Application Support/Capture/foreign.mp4").path
        bad["inputs"] = inputs
        try fixture.writeJournal(bad)
        let foreignJournal = try Data(contentsOf: fixture.journalURL)
        XCTAssertThrowsError(try fixture.resume())
        try fixture.assertPreserved(journal: foreignJournal, source: fixture.original)
    }

    func testLinkedCurrentOriginalAndLinkedExportParentAreRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let outside = fixture.base.appendingPathComponent("unrelated-generated-original.mp4")
        try fixture.original.write(to: outside)
        try FileManager.default.removeItem(at: fixture.source)
        try FileManager.default.createSymbolicLink(at: fixture.source, withDestinationURL: outside)
        let journal = try Data(contentsOf: fixture.journalURL)
        XCTAssertThrowsError(try fixture.resume())
        XCTAssertEqual(try Data(contentsOf: outside), fixture.original)
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), journal)
        try FileManager.default.removeItem(at: fixture.source)
        try FileManager.default.moveItem(at: outside, to: fixture.source)
        let held = fixture.base.appendingPathComponent("held-generated-exports")
        try FileManager.default.moveItem(at: fixture.exports, to: held)
        try FileManager.default.createSymbolicLink(at: fixture.exports, withDestinationURL: held)
        XCTAssertThrowsError(try fixture.resume())
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), journal)
        XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.original)
        XCTAssertEqual(try Data(contentsOf: held.appendingPathComponent(fixture.stage.lastPathComponent).appendingPathComponent(fixture.outputName)), fixture.outputBytes)
    }

    func testTimingOrRecordingIdentityChangesCannotReuseLegacyFingerprint() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = try Data(contentsOf: fixture.journalURL)
        XCTAssertThrowsError(try fixture.resume(pipelineVersion: 4))
        var changed = fixture.currentRecordings
        changed[0]["manualOffsetSeconds"] = 1.0
        XCTAssertThrowsError(try fixture.resume(recordings: changed))
        var changedIdentity = fixture.currentRecordings
        changedIdentity[0]["id"] = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try fixture.resume(recordings: changedIdentity, recordingId: UUID().uuidString.lowercased()))
        try fixture.assertPreserved(journal: journal, source: fixture.original)
    }

    func testExistingPreviousContainerAndForeignDestinationRemainUntouched() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = try Data(contentsOf: fixture.journalURL)
        try FileManager.default.createDirectory(at: fixture.oldContainer, withIntermediateDirectories: true)
        XCTAssertThrowsError(try fixture.resume())
        try fixture.assertPreserved(journal: journal, source: fixture.original)
        try FileManager.default.removeItem(at: fixture.oldContainer)
        try FileManager.default.createDirectory(at: fixture.target, withIntermediateDirectories: true)
        let foreign = fixture.target.appendingPathComponent("keep-generated.txt")
        let bytes = Data("foreign destination fixture must remain".utf8)
        try bytes.write(to: foreign)
        XCTAssertThrowsError(try fixture.resume())
        XCTAssertEqual(try Data(contentsOf: foreign), bytes)
        try fixture.assertPreserved(journal: journal, source: fixture.original)
    }

    func testReportAndDiscardPreserveMovedStageUntilRequestValidation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = try Data(contentsOf: fixture.journalURL)
        let manager = try fixture.manager()
        let report = try manager.report(staleAfterSeconds: 0)
        let pending = try XCTUnwrap(report["pending"] as? [[String: Any]])
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?["requiresResumeValidation"] as? Bool, true)
        XCTAssertEqual(report["cleanedExportIds"] as? [String], [])
        XCTAssertThrowsError(try manager.discard(fixture.exportId))
        try fixture.assertPreserved(journal: journal, source: fixture.original)
    }

    private final class Fixture {
        let base: URL, oldContainer: URL, currentContainer: URL, documents: URL, support: URL
        let exports: URL, source: URL, target: URL, stage: URL, output: URL, journalURL: URL
        let exportId = UUID().uuidString.lowercased(), recordingId = UUID().uuidString.lowercased()
        let outputName = "01 Creator Gameplay.mp4"
        let original = Data((0..<4096).map { UInt8(($0 * 73 + 19) & 255) })
        let outputBytes = Data((0..<2048).map { UInt8(($0 * 17 + 3) & 255) })
        let saved: [String: Any]
        let currentRecordings: [[String: Any]]
        let inputs: [[String: Any]]

        init() throws {
            let files = FileManager.default
            base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NativeExportRelocation-" + UUID().uuidString)
            let containers = base.appendingPathComponent("Containers/Data/Application", isDirectory: true)
            oldContainer = containers.appendingPathComponent(UUID().uuidString, isDirectory: true)
            currentContainer = containers.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let oldDocuments = oldContainer.appendingPathComponent("Documents", isDirectory: true)
            let oldSupport = oldContainer.appendingPathComponent("Library/Application Support", isDirectory: true)
            let oldExports = oldDocuments.appendingPathComponent("Exports", isDirectory: true)
            let oldSource = oldSupport.appendingPathComponent("Capture/" + UUID().uuidString + "/original.mp4")
            try files.createDirectory(at: oldSource.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createDirectory(at: oldExports, withIntermediateDirectories: true)
            try original.write(to: oldSource)
            let oldTarget = oldExports.appendingPathComponent("Editing export-" + exportId.prefix(8))
            let oldInputs: [[String: Any]] = [["path": oldSource.path, "sha256": Self.hash(original)]]
            let oldRecordings: [[String: Any]] = [["id": recordingId, "creatorDisplayName": "Creator", "startUtc": "2026-01-01T00:00:00Z", "segments": [["sequence": 0, "path": oldSource.path, "closed": true]]]]
            let oldFingerprint = try nativeExportFingerprint(["pipelineVersion": 3, "target": oldTarget.path, "recordings": oldRecordings, "inputs": oldInputs])
            let oldManager = try NativeExportRecovery(exportRoot: oldExports,
                registry: oldSupport.appendingPathComponent("EditingRecovery"), ownedRoots: [oldDocuments, oldSupport])
            let checkpoint = try oldManager.open(exportId: exportId, target: oldTarget, fingerprint: oldFingerprint,
                inputs: oldInputs, recordingIds: [recordingId], expectedFiles: [outputName], rawRecordings: oldRecordings, check: {})
            let oldStage = checkpoint.stage
            try outputBytes.write(to: oldStage.appendingPathComponent(outputName))
            try checkpoint.save(0, entry: ["id": recordingId, "videoFile": outputName, "audioTracks": [[String: Any]]()])
            try checkpoint.mark("interrupted")
            checkpoint.close()
            let oldJournal = oldSupport.appendingPathComponent("EditingRecovery/" + exportId + ".json")
            saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: oldJournal)) as? [String: Any])
            try files.moveItem(at: oldContainer, to: currentContainer)
            documents = currentContainer.appendingPathComponent("Documents", isDirectory: true)
            support = currentContainer.appendingPathComponent("Library/Application Support", isDirectory: true)
            exports = documents.appendingPathComponent("Exports", isDirectory: true)
            source = currentContainer.appendingPathComponent(String(oldSource.path.dropFirst(oldContainer.path.count + 1)))
            target = exports.appendingPathComponent(oldTarget.lastPathComponent)
            stage = exports.appendingPathComponent(oldStage.lastPathComponent)
            output = stage.appendingPathComponent(outputName)
            journalURL = support.appendingPathComponent("EditingRecovery/" + exportId + ".json")
            inputs = [["path": source.path, "sha256": Self.hash(original)]]
            currentRecordings = [["id": recordingId, "creatorDisplayName": "Creator", "startUtc": "2026-01-01T00:00:00Z", "segments": [["sequence": 0, "path": source.path, "closed": true]]]]
        }
        func manager() throws -> NativeExportRecovery {
            try NativeExportRecovery(exportRoot: exports, registry: support.appendingPathComponent("EditingRecovery"), ownedRoots: [documents, support])
        }
        func resume(target requestTarget: URL? = nil, recordings: [[String: Any]]? = nil, recordingId requestedId: String? = nil, pipelineVersion: Int = 3) throws -> NativeExportCheckpoint {
            let destination = requestTarget ?? target
            let raw = recordings ?? currentRecordings
            let fingerprint = try nativeExportFingerprint(["pipelineVersion": pipelineVersion, "target": destination.path, "recordings": raw, "inputs": inputs])
            return try manager().open(exportId: exportId, target: destination, fingerprint: fingerprint, inputs: inputs,
                recordingIds: [requestedId ?? recordingId], expectedFiles: [outputName], rawRecordings: raw, check: {})
        }
        func journal() throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as? [String: Any]) }
        func writeJournal(_ data: [String: Any]) throws { try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]).write(to: journalURL, options: .atomic) }
        func identity(_ url: URL) throws -> UInt64 { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber).uint64Value }
        func assertPreserved(journal: Data, source expectedSource: Data) throws {
            XCTAssertEqual(try Data(contentsOf: journalURL), journal)
            XCTAssertEqual(try Data(contentsOf: source), expectedSource)
            XCTAssertEqual(try Data(contentsOf: output), outputBytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        }
        func remove() { try? FileManager.default.removeItem(at: base) }
        private static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    }
}
