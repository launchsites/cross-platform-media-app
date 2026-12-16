import XCTest
@testable import CaptureCore

final class StreamingBackpressureTests: XCTestCase {
    func testSlowReceiverTripsAtQueueBudgetOnceDespiteOutputTrickle() {
        var policy = StreamingBackpressurePolicy()
        for second in 0..<8 {
            XCTAssertNil(policy.observe(queuedBytes: second * 1_048_576,
                totalBytesOut: second * 32, now: UInt64(second) * 1_000_000_000))
        }
        XCTAssertEqual(policy.observe(queuedBytes: 8 * 1_048_576, totalBytesOut: 256,
            now: 8_000_000_000), .queueLimit)
        XCTAssertNil(policy.observe(queuedBytes: 9 * 1_048_576, totalBytesOut: 300,
            now: 9_000_000_000))
    }

    func testStalledReceiverTripsAfterFiveSecondsWithQueuedMedia() {
        var policy = StreamingBackpressurePolicy()
        XCTAssertNil(policy.observe(queuedBytes: 100, totalBytesOut: 42, now: 10_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 200, totalBytesOut: 42, now: 14_999_999_999))
        XCTAssertEqual(policy.observe(queuedBytes: 300, totalBytesOut: 42, now: 15_000_000_000), .stalled)
    }

    func testIdleAndRecoveringConnectionsDoNotAccumulateStallTime() {
        var policy = StreamingBackpressurePolicy()
        XCTAssertNil(policy.observe(queuedBytes: 0, totalBytesOut: 0, now: 1))
        XCTAssertNil(policy.observe(queuedBytes: 0, totalBytesOut: 0, now: 100_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 100, totalBytesOut: 1, now: 101_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 200, totalBytesOut: 2, now: 105_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 0, totalBytesOut: 2, now: 109_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 100, totalBytesOut: 2, now: 110_000_000_000))
        XCTAssertNil(policy.observe(queuedBytes: 100, totalBytesOut: 2, now: 114_000_000_000))
        XCTAssertEqual(policy.observe(queuedBytes: 100, totalBytesOut: 2, now: 115_000_000_000), .stalled)
    }

    func testInvalidTransportCountersFailClosedAndNewConnectionResetsPolicy() {
        var old = StreamingBackpressurePolicy()
        XCTAssertEqual(old.observe(queuedBytes: -1, totalBytesOut: 0, now: 0), .invalidReport)
        XCTAssertNil(old.observe(queuedBytes: 1, totalBytesOut: 0, now: 10_000_000_000))
        var replacement = StreamingBackpressurePolicy()
        XCTAssertNil(replacement.observe(queuedBytes: 1, totalBytesOut: 0, now: 10_000_000_000))
    }
}
