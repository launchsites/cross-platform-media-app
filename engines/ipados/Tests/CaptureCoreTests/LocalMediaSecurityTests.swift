import AVFoundation
import Foundation
import XCTest
@testable import CaptureCore

final class LocalMediaSecurityTests: XCTestCase {
    private func fixture(_ data: Data, run: (URL) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try run(file)
    }
    private func box(_ type: String, _ payload: Data) -> Data {
        let size = UInt32(payload.count + 8)
        var data = Data([UInt8((size >> 24) & 255), UInt8((size >> 16) & 255),
                         UInt8((size >> 8) & 255), UInt8(size & 255)])
        data.append(Data(type.utf8)); data.append(payload); return data
    }
    func testHLSPlaylistRenamedMP4IsRejectedBeforeAssetLoading() throws {
        try fixture(Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\nfile:///private/secret\n".utf8)) {
            XCTAssertThrowsError(try LocalMP4Asset.validateContainer($0))
        }
    }
    func testReferenceMovieBrandIsRejected() throws {
        let header = box("ftyp", Data("qt  ".utf8) + Data(repeating: 0, count: 8))
        try fixture(header + box("moov", Data()) + box("mdat", Data([1]))) {
            XCTAssertThrowsError(try LocalMP4Asset.validateContainer($0))
        }
    }
    func testStructurallyBoundedContainerCanProceedToCodecValidation() throws {
        let header = box("ftyp", Data("isom".utf8) + Data(repeating: 0, count: 4) + Data("iso2mp41".utf8))
        // This is only a box-layout fixture, not a playable-video claim.
        try fixture(header + box("moov", Data()) + box("mdat", Data([1, 2]))) {
            XCTAssertNoThrow(try LocalMP4Asset.validateContainer($0))
        }
    }
    func testOversizedBoxCannotReadBeyondFile() throws {
        var bytes = box("ftyp", Data("isom".utf8) + Data(repeating: 0, count: 16))
        bytes[0] = 127
        try fixture(bytes) { XCTAssertThrowsError(try LocalMP4Asset.validateContainer($0)) }
    }
    func testAllExternalAssetReferencesAreForbidden() {
        let value = LocalMP4Asset.options[AVURLAssetReferenceRestrictionsKey] as? NSNumber
        XCTAssertEqual(value?.uint64Value, UInt64(AVAssetReferenceRestrictions.forbidAll.rawValue))
    }
}
