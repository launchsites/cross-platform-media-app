import AVFoundation
import XCTest
@testable import CaptureCore

/// Real CoreMedia PCM buffers exercise the production meter and copy API.
/// Apple-platform execution is required; these are not simulated activity values.
final class NativeAudioMeterTests: XCTestCase {
    func testStereoRMSIncludesBothChannelsAndDeliveryIsThrottled() throws {
        var now: UInt64 = 0
        let meter = NativeAudioMeter(clock: { now })
        let values = (0..<1024).flatMap { _ in [Float(0.25), Float(0.75)] }
        let sample = try pcm(values, floating: true, channels: 2)
        XCTAssertNil(meter.process(sample))
        now = 100_000_000
        XCTAssertNil(meter.process(sample))
        now = 199_000_000
        XCTAssertNil(meter.process(sample))
        now = 200_000_000
        let actual = try XCTUnwrap(meter.process(sample))
        XCTAssertEqual(actual.rms, sqrt((0.25 * 0.25 + 0.75 * 0.75) / 2), accuracy: 0.000001)
        XCTAssertEqual(actual.peak, 0.75, accuracy: 0.000001)
    }

    func testShortIntegerPulseBetweenDeliveriesIsNotLost() throws {
        var now: UInt64 = 0
        let meter = NativeAudioMeter(clock: { now })
        XCTAssertNil(meter.process(try pcm(Array(repeating: Int16.max, count: 1024), floating: false)))
        now = 200_000_000
        let actual = try XCTUnwrap(meter.process(try pcm(Array(repeating: Int16(0), count: 1024), floating: false)))
        let fullScale = Double(Int16.max) / 32768
        XCTAssertEqual(actual.peak, fullScale, accuracy: 0.000001)
        XCTAssertEqual(actual.rms, fullScale / sqrt(2), accuracy: 0.000001)
    }

    func testNonfiniteInputClearsTheWindowAndWarnsOnce() throws {
        var now: UInt64 = 0
        var warnings = 0
        let meter = NativeAudioMeter(onUnavailable: { _ in warnings += 1 }, clock: { now })
        XCTAssertNil(meter.process(try pcm(Array(repeating: Float(0.25), count: 1024), floating: true)))
        let invalid = try pcm(Array(repeating: Float.nan, count: 1024), floating: true)
        now = 100_000_000; XCTAssertNil(meter.process(invalid))
        now = 200_000_000; XCTAssertNil(meter.process(invalid))
        XCTAssertEqual(warnings, 1)
        let valid = try pcm(Array(repeating: Float(0.5), count: 1024), floating: true)
        now = 300_000_000; XCTAssertNil(meter.process(valid))
        now = 500_000_000
        let actual = try XCTUnwrap(meter.process(valid))
        XCTAssertEqual(actual.rms, 0.5, accuracy: 0.000001)
        XCTAssertEqual(actual.peak, 0.5, accuracy: 0.000001)
    }

    func testOversizedBuffersAreUnavailableWhileRealSilenceIsZero() throws {
        var now: UInt64 = 0
        var warnings = 0
        let meter = NativeAudioMeter(onUnavailable: { _ in warnings += 1 }, clock: { now })
        let oversized = try pcm(Array(repeating: Float(0), count: 9000), floating: true)
        XCTAssertNil(meter.process(oversized))
        now = 200_000_000; XCTAssertNil(meter.process(oversized))
        XCTAssertEqual(warnings, 1)
        meter.reset()
        let silence = try pcm(Array(repeating: Float(0), count: 1024), floating: true)
        XCTAssertNil(meter.process(silence))
        now = 400_000_000
        let actual = try XCTUnwrap(meter.process(silence))
        XCTAssertEqual(actual.rms, 0)
        XCTAssertEqual(actual.peak, 0)
    }

    private func pcm<T>(_ values: [T], floating: Bool, channels: UInt32 = 1) throws -> CMSampleBuffer {
        let bytesPerFrame = MemoryLayout<T>.size * Int(channels)
        let frames = values.count / Int(channels)
        var basic = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: (floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame), mFramesPerPacket: 1, mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: channels, mBitsPerChannel: UInt32(MemoryLayout<T>.size * 8), mReserved: 0)
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &basic,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: values.count * MemoryLayout<T>.size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: values.count * MemoryLayout<T>.size,
            flags: 0, blockBufferOut: &block), noErr)
        let storage = try XCTUnwrap(block)
        let copied = values.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: storage,
                offsetIntoDestination: 0, dataLength: bytes.count)
        }
        XCTAssertEqual(copied, noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = bytesPerFrame
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: storage,
            formatDescription: try XCTUnwrap(description), sampleCount: frames,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}
