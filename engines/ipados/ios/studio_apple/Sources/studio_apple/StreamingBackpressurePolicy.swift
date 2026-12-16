import Foundation

/// A report-driven circuit breaker for the upstream encoded socket queue.
/// The monitor samples periodically: this is not a hard instantaneous RAM cap.
struct StreamingBackpressurePolicy {
    static let maximumQueuedBytes = 8 * 1_048_576
    static let maximumStallNanoseconds: UInt64 = 5_000_000_000
    enum Reason: String, Equatable { case queueLimit, stalled, invalidReport }
    private var previousBytes: Int?
    private var previouslyQueued = false
    private var lastProgress: UInt64?
    private var tripped = false

    mutating func observe(queuedBytes: Int, totalBytesOut: Int, now: UInt64) -> Reason? {
        guard !tripped else { return nil }
        let reason: Reason?
        if queuedBytes < 0 || totalBytesOut < 0 {
            reason = .invalidReport
        } else if queuedBytes >= Self.maximumQueuedBytes {
            reason = .queueLimit
        } else {
            if queuedBytes == 0 || !previouslyQueued || previousBytes == nil || totalBytesOut != previousBytes {
                lastProgress = now
            }
            previousBytes = totalBytesOut
            previouslyQueued = queuedBytes > 0
            if queuedBytes > 0, let lastProgress, now >= lastProgress,
               now - lastProgress >= Self.maximumStallNanoseconds {
                reason = .stalled
            } else { reason = nil }
        }
        if reason != nil { tripped = true }
        return reason
    }
}
