import AVFoundation
import VideoToolbox

/// Shared by live capture and production-linked codec stress tests. The average
/// bitrate is a quality target; a separate documented VT window limits spikes.
/// FragmentStore's independent callback guard remains the final stop boundary.
enum CaptureWriterConfiguration {
    static func makeWriter() -> AVAssetWriter {
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: CapturePolicy.fragmentSeconds, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        return writer
    }

    static func videoSettings(width: Int, height: Int, frameRate: Double, bitrate: Int) throws -> [String: Any] {
        guard width > 0, height > 0, CapturePolicy.supportsGameplayRate(frameRate),
              (2_000_000...24_000_000).contains(bitrate) else {
            throw CaptureFailure.unavailable("The requested recording format or bitrate is not supported.")
        }
        // 1.5 * bitrate * two seconds / eight bits per byte. Integer targets
        // above are bounded before multiplication. VideoToolbox expects bytes,
        // seconds pairs; AVVideoCompressionPropertiesKey explicitly accepts VT
        // property keys. Do not silently discard this optional encoder request.
        let maximumWindowBytes = Int64(bitrate) * 3 / 8
        return [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoMaxKeyFrameIntervalDurationKey: CapturePolicy.fragmentSeconds,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                kVTCompressionPropertyKey_DataRateLimits as String:
                    [NSNumber(value: maximumWindowBytes), NSNumber(value: CapturePolicy.fragmentSeconds)]]]
    }

    static func audioSettings() -> [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
         AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000]
    }
}
