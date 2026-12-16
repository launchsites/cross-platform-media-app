import XCTest
import CoreVideo
import AVFoundation
import VideoToolbox
@testable import CaptureCore

final class CapturePolicyTests: XCTestCase {
    func testRotationReservesHeadroomForMuxerAndKeyframes() {
        XCTAssertTrue(CapturePolicy.shouldRotate(elapsed: 10, bytes: 1_690_000_000,
            nextFragmentBytes: 12_000_000, segmentSeconds: 300))
        XCTAssertLessThan(CapturePolicy.rotationBytes, CapturePolicy.maximumSegmentBytes)
    }
    func testTimeAndSizeActIndependently() {
        XCTAssertTrue(CapturePolicy.shouldRotate(elapsed: 300, bytes: 10,
            nextFragmentBytes: 10, segmentSeconds: 300))
        XCTAssertFalse(CapturePolicy.shouldRotate(elapsed: 20, bytes: 10,
            nextFragmentBytes: 10, segmentSeconds: 300))
    }
    func testPixelFormatSelectionUsesOnlyAdvertisedUncompressedFormats() {
        XCTAssertEqual(CapturePolicy.capturePixelFormat(supported: [kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual(CapturePolicy.capturePixelFormat(supported: [kCVPixelFormatType_32BGRA]), kCVPixelFormatType_32BGRA)
        XCTAssertNil(CapturePolicy.capturePixelFormat(supported: []))
        XCTAssertNil(CapturePolicy.capturePixelFormat(supported: [0]))
    }
    func testUnsafeDurationRejected() {
        XCTAssertFalse(CapturePolicy.validate(segmentSeconds: 0))
        XCTAssertFalse(CapturePolicy.validate(segmentSeconds: 3600))
    }
    func testQualityOrdersTargetsAndUsesActualCaptureCadence() {
        let standard = CapturePolicy.videoBitrate(quality: .standard, width: 1920, height: 1080, frameRate: 60)
        let high = CapturePolicy.videoBitrate(quality: .high, width: 1920, height: 1080, frameRate: 60)
        let best = CapturePolicy.videoBitrate(quality: .best, width: 1920, height: 1080, frameRate: 60)
        XCTAssertLessThan(standard, high)
        XCTAssertLessThan(high, best)
        XCTAssertEqual(best, 24_000_000)
        XCTAssertEqual(CapturePolicy.videoBitrate(quality: .high, width: 1920, height: 1080, frameRate: 30), 8_000_000)
    }

    func testFractionalCaptureRatesKeepExactNativeFrameDurations() {
        XCTAssertTrue(CapturePolicy.supportsGameplayRate(60_000.0 / 1001.0))
        XCTAssertEqual(CapturePolicy.frameDuration(for: 60_000.0 / 1001.0).value, 1001)
        XCTAssertEqual(CapturePolicy.frameDuration(for: 60_000.0 / 1001.0).timescale, 60_000)
        XCTAssertFalse(CapturePolicy.supportsGameplayRate(59))
    }

    func testRecordingFactoryRequiresRateCeilingAndKeepsIndependentFragmentGuard() throws {
        let writer = CaptureWriterConfiguration.makeWriter()
        XCTAssertEqual(writer.outputFileTypeProfile, .mpeg4AppleHLS)
        XCTAssertEqual(writer.movieTimeScale, 0)
        XCTAssertEqual(writer.preferredOutputSegmentInterval.seconds, 2)
        let settings = try CaptureWriterConfiguration.videoSettings(width: 1920, height: 1080,
            frameRate: 60, bitrate: 24_000_000)
        let compression = try XCTUnwrap(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
        let limits = try XCTUnwrap(compression[kVTCompressionPropertyKey_DataRateLimits as String] as? [NSNumber])
        XCTAssertEqual(limits.map(\.doubleValue), [9_000_000, 2])
        XCTAssertEqual(compression[AVVideoAverageBitRateKey] as? Int, 24_000_000)
        XCTAssertLessThan(limits[0].intValue, CapturePolicy.maximumFragmentBytes)
        XCTAssertThrowsError(try CaptureWriterConfiguration.videoSettings(width: 1920, height: 1080,
            frameRate: 60, bitrate: Int.max))
    }

}
