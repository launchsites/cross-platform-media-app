import AVFoundation
import Foundation

/// Copies sample timing metadata while sharing the original pixel/audio storage.
/// Feeding a zero-origin timeline makes segment reports unambiguous even when the
/// physical capture clock's timestamps are large host-time values.
enum CaptureTimestampNormalizer {
    static func copy(_ sample: CMSampleBuffer, origin: CMTime) throws -> CMSampleBuffer {
        var needed = 0
        let query = CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0,
            arrayToFill: nil, entriesNeededOut: &needed)
        guard query == noErr || query == kCMSampleBufferError_ArrayTooSmall,
              needed > 0, needed <= 8192 else { throw failure() }
        var timing = Array(repeating: CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: .invalid, decodeTimeStamp: .invalid), count: needed)
        let status = timing.withUnsafeMutableBufferPointer { buffer in
            CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: needed,
                arrayToFill: buffer.baseAddress, entriesNeededOut: nil)
        }
        guard status == noErr else { throw failure() }
        for index in timing.indices {
            guard timing[index].presentationTimeStamp.isNumeric else { throw failure() }
            timing[index].presentationTimeStamp = CMTimeSubtract(timing[index].presentationTimeStamp, origin)
            if timing[index].decodeTimeStamp.isNumeric {
                timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, origin)
            }
        }
        var result: CMSampleBuffer?
        let copied = timing.withUnsafeBufferPointer { buffer in
            CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                sampleTimingEntryCount: needed, sampleTimingArray: buffer.baseAddress,
                sampleBufferOut: &result)
        }
        guard copied == noErr, let result else { throw failure() }
        return result
    }
    private static func failure() -> CaptureFailure {
        .writer("The capture timestamps could not be normalized safely")
    }
}
