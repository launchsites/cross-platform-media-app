import Foundation
import CoreMedia
import CoreVideo

/// Shared by the capture path and deterministic policy tests; values are conservative,
/// not measurements of a specific capture card.
public enum RecordingQuality: String {
    case standard, high, best
}

public struct CapturePolicy {
    public static let fragmentSeconds: Double = 2
    // Bound application-retained delegate data independently of logical part
    // sizes. At the highest 24 Mbps target a two-second fragment is about 6 MB;
    // this permits over five times that nominal size before stopping safely.
    // Average bitrate is not an encoder-enforced maximum.
    public static let maximumInitializationBytes = 1_048_576
    public static let maximumFragmentBytes = 33_554_432
    public static let maximumFragmentJournalBytes = 65_536
    public static let defaultSegmentSeconds: Double = 300
    public static let rotationBytes: Int64 = 1_700_000_000
    public static let maximumSegmentBytes: Int64 = 1_800_000_000
    public static let finalizationReserveBytes: Int64 = 3_000_000_000

    /// Prefer compact 8-bit YUV while accepting only formats the configured
    /// output actually advertises. BGRA is a supported uncompressed fallback.
    public static func capturePixelFormat(supported: [OSType]) -> OSType? {
        [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_32BGRA].first { supported.contains($0) }
    }

    // Keep the second encoder bounded independently of the saved game.
    static func liveSize(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width >= 16, height >= 16 else { return (width, height) }
        let scale = min(1, 1280.0 / Double(width), 720.0 / Double(height))
        func even(_ value: Int) -> Int { max(16, Int(Double(value) * scale) / 2 * 2) }
        return (even(width), even(height))
    }

    public static let gameplayFrameRates = [30.0, 30_000.0 / 1001.0, 60.0, 60_000.0 / 1001.0]
    public static func supportsGameplayRate(_ rate: Double) -> Bool {
        rate.isFinite && gameplayFrameRates.contains { abs($0 - rate) < 0.000001 }
    }
    public static func frameDuration(for rate: Double) -> CMTime {
        if abs(rate - 30_000.0 / 1001.0) < 0.000001 { return CMTime(value: 1001, timescale: 30_000) }
        if abs(rate - 60_000.0 / 1001.0) < 0.000001 { return CMTime(value: 1001, timescale: 60_000) }
        if abs(rate - 30) < 0.000001 { return CMTime(value: 1, timescale: 30) }
        if abs(rate - 60) < 0.000001 { return CMTime(value: 1, timescale: 60) }
        return .invalid
    }

    /// Match a nominal gameplay preset to a duration the device actually permits.
    /// UVC intervals use 100 ns units; fixed 30/60 FPS advertisements can therefore
    /// sit just outside their nominal reciprocal. Never use an FPS-wide tolerance
    /// (which could merge 60 with 60000/1001), or configure an out-of-range duration.
    public static func supportedFrameDuration(for rate: Double,
            ranges: [(min: CMTime, max: CMTime)]) -> CMTime? {
        guard supportsGameplayRate(rate) else { return nil }
        let nominal = frameDuration(for: rate)
        let quantum = CMTime(value: 1, timescale: 10_000_000)
        // The four canonical preset denominators have an LCM with 10 MHz of
        // at most 30 MHz. These bounds are exact, with no floating-point epsilon.
        let lower = CMTimeSubtract(nominal, quantum)
        let upper = CMTimeAdd(nominal, quantum)
        func positiveDuration(_ time: CMTime) -> Bool {
            time.isNumeric && time.timescale > 0 && time.value > 0 && time.epoch == 0
        }
        var nearest: CMTime?
        for range in ranges {
            guard positiveDuration(range.min), positiveDuration(range.max),
                  CMTimeCompare(range.min, range.max) <= 0 else { continue }
            if CMTimeCompare(nominal, range.min) >= 0,
               CMTimeCompare(nominal, range.max) <= 0 { return nominal }
            let boundary = CMTimeCompare(nominal, range.min) < 0 ? range.min : range.max
            guard CMTimeCompare(boundary, lower) >= 0,
                  CMTimeCompare(boundary, upper) <= 0 else { continue }
            // Floating point only ranks already-admitted boundaries; it cannot
            // expand the exact one-quantum acceptance interval above.
            if nearest == nil || abs(boundary.seconds - nominal.seconds) < abs(nearest!.seconds - nominal.seconds) {
                nearest = boundary
            }
        }
        return nearest
    }

    /// A target encoder rate, not a hardware capability or measured output rate.
    /// Video dimensions/cadence come from the selected supported capture format.
    public static func videoBitrate(quality: RecordingQuality, width: Int, height: Int,
                                    frameRate: Double) -> Int {
        let fullHD60 = 1920.0 * 1080.0 * 60.0
        let scale = max(0.25, min(1, Double(width) * Double(height) * frameRate / fullHD60))
        let reference: Double
        switch quality {
        case .standard: reference = 8_000_000
        case .high: reference = 16_000_000
        case .best: reference = 24_000_000
        }
        return max(2_000_000, Int((reference * scale).rounded()))
    }

    public static func shouldRotate(elapsed: Double, bytes: Int64,
                                    nextFragmentBytes: Int64,
                                    segmentSeconds: Double) -> Bool {
        elapsed >= segmentSeconds || bytes + nextFragmentBytes >= rotationBytes
    }

    public static func validate(segmentSeconds: Double) -> Bool {
        segmentSeconds >= 10 && segmentSeconds <= 300
    }
}

public enum CaptureFailure: LocalizedError {
    case unavailable(String)
    case permission
    case storage
    case invalidState
    case writer(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .permission: return "Allow camera and microphone access in Settings to test recording."
        case .storage: return "Storage is nearly full. Your completed footage has been kept."
        case .invalidState: return "Finish the current recording before changing equipment."
        case .writer(let detail): return "The recording could not be saved: \(detail)"
        }
    }
}
