import AVFoundation
import ImageIO
import XCTest
@testable import CaptureCore

final class RecentGameFramesTests: XCTestCase {
    func testRecentFramesAreSampledBoundedAndClearedBetweenRecordings() throws {
        try XCTSkipIf(ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
        let owner = DispatchQueue(label: "test.owner")
        let worker = DispatchQueue(label: "test.worker")
        let cache = RecentGameFrames(owner: owner, worker: worker)
        func offer(_ second: Int) throws {
            let sample = try frame(second)
            owner.sync { cache.offer(sample) }
            worker.sync {}
        }
        func read(_ second: Double) -> Data? { owner.sync { cache.nearest(seconds: second) } }
        try offer(0)
        let data = try XCTUnwrap(read(0))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 256)
        XCTAssertEqual(image.height, 144)
        XCTAssertLessThanOrEqual(data.count, 48 * 1024)
        try offer(4)
        XCTAssertNil(read(6))
        for index in 1...65 { try offer(index * 5) }
        XCTAssertNil(read(0))
        XCTAssertNotNil(read(325))
        XCTAssertNil(read(331))
        let pending = try frame(330)
        owner.sync {
            cache.offer(pending)
            cache.reset()
        }
        worker.sync {}
        XCTAssertNil(read(330))
        try offer(0)
        XCTAssertNotNil(read(0))
    }

    private func frame(_ second: Int) throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
        let pixel = try XCTUnwrap(image)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixel, []), kCVReturnSuccess)
        memset(CVPixelBufferGetBaseAddress(pixel), 255, CVPixelBufferGetBytesPerRow(pixel) * 180)
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,
            imageBuffer: pixel, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: Int64(second), timescale: 1), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let description = try XCTUnwrap(format)
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}
