import Foundation
import XCTest
@testable import CaptureCore

final class OverlayPolicyTests: XCTestCase {
    private func layer(_ id: String, kind: String = "text", visible: Bool = true) -> [String: Any] {
        ["id": id, "kind": kind, "text": "Actual supplied text", "visible": visible,
         "x": 0.1, "y": 0.1, "width": 0.5, "height": 0.2]
    }
    func testOrderedLayersKeepUniqueIdentifiersAndVisibility() throws {
        let parsed = try OverlayLayerDefinition.parse(arguments: ["layers": [layer("second"), layer("first", visible: false)]])
        XCTAssertEqual(parsed.map(\.id), ["second", "first"])
        XCTAssertFalse(parsed[1].visible)
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": [layer("same"), layer("same")]]))
    }
    func testLayerAndDynamicSourceLimitsAreIndependent() throws {
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": (0..<9).map { layer("layer\($0)") }]))
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": [layer("a", kind: "video"), layer("b", kind: "video")]]))
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": [layer("a", kind: "browser"), layer("b", kind: "browser", visible: false)]]))
        XCTAssertEqual(try OverlayLayerDefinition.parse(arguments: ["layers": [layer("a", kind: "video"), layer("b", kind: "browser")]]).count, 2)
    }
    func testInvalidRectanglesAndBooleanCoordinatesAreRejected() {
        var outside = layer("outside"); outside["x"] = 0.9
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": [outside]]))
        var boolean = layer("boolean"); boolean["x"] = false
        XCTAssertThrowsError(try OverlayLayerDefinition.parse(arguments: ["layers": [boolean]]))
    }
    func testCounterUsesActualZeroAndNeverInventsMissingValues() throws {
        XCTAssertEqual(try OverlayRasterizer.text(arguments: ["value": 0], kind: "counter"), "0")
        XCTAssertEqual(try OverlayRasterizer.text(arguments: ["value": 12, "label": "Viewers"], kind: "counter"), "Viewers: 12")
        XCTAssertThrowsError(try OverlayRasterizer.text(arguments: [:], kind: "counter"))
        XCTAssertThrowsError(try OverlayRasterizer.text(arguments: ["value": true], kind: "counter"))
        XCTAssertThrowsError(try OverlayRasterizer.text(arguments: ["value": -1], kind: "counter"))
        XCTAssertThrowsError(try OverlayRasterizer.text(arguments: ["value": 1.5], kind: "counter"))
    }
    func testProvidedStatusTextIsPreservedRatherThanReplacedWithANumber() throws {
        XCTAssertEqual(try OverlayRasterizer.text(arguments: ["text": "Subscriber count unavailable"], kind: "counter"),
                       "Subscriber count unavailable")
        XCTAssertEqual(try OverlayRasterizer.text(arguments: ["text": "Connecting…"], kind: "chat"), "Connecting…")
    }
    func testChatShowsOnlyLatestActualMessagesWithBoundedText() throws {
        let messages = (0..<10).map { ["author": "User\($0)", "text": "Message\($0)"] }
        let rendered = try OverlayRasterizer.text(arguments: ["messages": messages], kind: "chat")
        XCTAssertEqual(rendered, "User7: Message7\nUser8: Message8\nUser9: Message9")
        XCTAssertEqual(try OverlayRasterizer.text(arguments: ["messages": []], kind: "chat"), "")
        XCTAssertThrowsError(try OverlayRasterizer.text(arguments: ["messages": Array(repeating: "x", count: 257)], kind: "chat"))
    }
    func testBrowserRequiresExplicitHTTPSAndSameOriginForTopLevelNavigation() throws {
        let approved = try OverlayBrowserPolicy.validateURL("https://overlay.example/path?token=private")
        XCTAssertEqual(approved.origin, "https://overlay.example:443")
        XCTAssertTrue(OverlayBrowserPolicy.allowsNavigation(target: URL(string: "https://overlay.example/next")!,
            mainFrame: true, hasTargetFrame: true, approvedOrigin: approved.origin, download: false))
        XCTAssertFalse(OverlayBrowserPolicy.allowsNavigation(target: URL(string: "https://unapproved.example/")!,
            mainFrame: true, hasTargetFrame: true, approvedOrigin: approved.origin, download: false))
        XCTAssertThrowsError(try OverlayBrowserPolicy.validateURL("http://overlay.example/"))
        XCTAssertThrowsError(try OverlayBrowserPolicy.validateURL("file:///etc/passwd"))
        XCTAssertThrowsError(try OverlayBrowserPolicy.validateURL("https://user:password@overlay.example/"))
    }
    func testBrowserRejectsDownloadsNewWindowsAndFileSubframes() throws {
        let origin = try OverlayBrowserPolicy.validateURL("https://overlay.example/").origin
        let page = URL(string: "https://overlay.example/")!
        XCTAssertFalse(OverlayBrowserPolicy.allowsNavigation(target: page, mainFrame: true,
            hasTargetFrame: true, approvedOrigin: origin, download: true))
        XCTAssertFalse(OverlayBrowserPolicy.allowsNavigation(target: page, mainFrame: true,
            hasTargetFrame: false, approvedOrigin: origin, download: false))
        XCTAssertFalse(OverlayBrowserPolicy.allowsNavigation(target: URL(fileURLWithPath: "/tmp/private"), mainFrame: false,
            hasTargetFrame: true, approvedOrigin: origin, download: false))
    }
}
