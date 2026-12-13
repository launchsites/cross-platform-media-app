import Foundation
import XCTest
@testable import CaptureCore

final class SandboxMediaValidatorTests: XCTestCase {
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
