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

    func testCapturedUvcAdvertisementsSelectTheirActualDurations() throws {
        // Captured public AVFoundation metadata from the connected 345f:2131
        // device. Its fixed reported FPS values lie above nominal 30 and 60.
        for (rate, duration) in [(30.0, CMTime(value: 1_000_000, timescale: 30_000_030)),
                                 (60.0, CMTime(value: 1_000_000, timescale: 60_000_240)),
                                 (30.0, CMTime(value: 333_333, timescale: 10_000_000)),
                                 (60.0, CMTime(value: 166_666, timescale: 10_000_000))] {
            XCTAssertGreaterThan(1 / duration.seconds, rate)
            let selected = try XCTUnwrap(CapturePolicy.supportedFrameDuration(
                for: rate, ranges: [(min: duration, max: duration)]))
            XCTAssertEqual(selected.value, duration.value)
            XCTAssertEqual(selected.timescale, duration.timescale)
            XCTAssertNotEqual(CMTimeCompare(selected, CapturePolicy.frameDuration(for: rate)), 0)
        }
    }

    func testUvcMatchingHasAnExactOneQuantumBoundary() {
        let quantum = CMTime(value: 1, timescale: 10_000_000)
        for rate in CapturePolicy.gameplayFrameRates {
            let nominal = CapturePolicy.frameDuration(for: rate)
            for boundary in [CMTimeSubtract(nominal, quantum), CMTimeAdd(nominal, quantum)] {
                let selected = CapturePolicy.supportedFrameDuration(
                    for: rate, ranges: [(min: boundary, max: boundary)])
                XCTAssertEqual(selected, boundary)
            }
            let outside = CMTimeAdd(nominal, CMTime(value: 4, timescale: 30_000_000))
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: rate, ranges: [(min: outside, max: outside)]))
        }
        // 100.666... ns beyond 1/30: distinct timescales must not round the
        // boundary inward or acquire a broad floating-point epsilon.
        let justOutside = CMTime(value: 33_333_434, timescale: 1_000_000_000)
        XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 30, ranges: [(min: justOutside, max: justOutside)]))
        let oneNanosecondEarlier = CMTime(value: 33_333_433, timescale: 1_000_000_000)
        XCTAssertEqual(CapturePolicy.supportedFrameDuration(for: 30,
            ranges: [(min: oneNanosecondEarlier, max: oneNanosecondEarlier)]), oneNanosecondEarlier)
    }

    func testIntegerAndNtscPresetsCannotAdoptOneAnothersFixedRates() {
        for (integer, fractional) in [(30.0, 30_000.0 / 1001.0), (60.0, 60_000.0 / 1001.0)] {
            let integerDuration = CapturePolicy.frameDuration(for: integer)
            let fractionalDuration = CapturePolicy.frameDuration(for: fractional)
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: integer,
                ranges: [(min: fractionalDuration, max: fractionalDuration)]))
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: fractional,
                ranges: [(min: integerDuration, max: integerDuration)]))
            XCTAssertEqual(CapturePolicy.supportedFrameDuration(for: fractional,
                ranges: [(min: fractionalDuration, max: fractionalDuration)]), fractionalDuration)
        }
        let ntscUvc = CMTime(value: 166_833, timescale: 10_000_000)
        XCTAssertEqual(CapturePolicy.supportedFrameDuration(for: 60_000.0 / 1001.0,
            ranges: [(min: ntscUvc, max: ntscUvc)]), ntscUvc)
        XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 60, ranges: [(min: ntscUvc, max: ntscUvc)]))
    }

    func testActualRangesPreferExactNominalAndNearestLegalBoundary() {
        let nominal = CMTime(value: 1, timescale: 30)
        let quantized = CMTime(value: 333_333, timescale: 10_000_000)
        let wide = (min: CMTime(value: 1, timescale: 60), max: CMTime(value: 1, timescale: 15))
        XCTAssertEqual(CapturePolicy.supportedFrameDuration(for: 30,
            ranges: [(min: quantized, max: quantized), wide]), nominal)
        let further = CMTime(value: 999_998, timescale: 30_000_000)
        XCTAssertEqual(CapturePolicy.supportedFrameDuration(for: 30,
            ranges: [(min: further, max: further), (min: quantized, max: quantized)]), quantized)
        for rate in [25.0, 50.0, 120.0, 0.0, -30.0, Double.nan, Double.infinity] {
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: rate, ranges: [wide]))
        }
    }

    func testInvalidFrameDurationRangesCannotAuthorizeConfiguration() {
        let nominal = CMTime(value: 1, timescale: 30)
        let epoch = CMTime(value: 1, timescale: 30, flags: .valid, epoch: 1)
        for invalid in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity,
                        .zero, CMTime(value: -1, timescale: 30), CMTime(value: 1, timescale: 0), epoch] {
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 30, ranges: [(min: invalid, max: nominal)]))
            XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 30, ranges: [(min: nominal, max: invalid)]))
        }
        XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 30,
            ranges: [(min: CMTime(value: 1, timescale: 15), max: nominal)]))
        XCTAssertNil(CapturePolicy.supportedFrameDuration(for: 30, ranges: []))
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
