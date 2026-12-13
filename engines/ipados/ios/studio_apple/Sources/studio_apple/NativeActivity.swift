import Foundation
import UIKit

/// One owner of the system idle flag with independent operation leases. Releasing
/// a transfer lease cannot let the display sleep during capture or export.
enum NativeActivity {
    private static let lock = NSLock()
    private static var reasons: Set<String> = []

    static func set(_ reason: String, active: Bool) {
        lock.lock()
        if active { reasons.insert(reason) } else { reasons.remove(reason) }
        lock.unlock()
        DispatchQueue.main.async {
            // Read the current set on execution, not a possibly stale queued value.
            lock.lock()
            let enabled = !reasons.isEmpty
            lock.unlock()
            UIApplication.shared.isIdleTimerDisabled = enabled
        }
    }

    static var activeReasons: [String] {
        lock.lock()
        defer { lock.unlock() }
        return reasons.sorted()
    }
}
