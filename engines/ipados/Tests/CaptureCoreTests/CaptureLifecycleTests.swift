import AVFoundation
import UIKit
import XCTest
@testable import CaptureCore

final class CaptureLifecycleTests: XCTestCase {
    func testIdleLifecycleNotificationsDoNotReportInterruptedRecording() {
        var interruptions = 0
        let engine = CaptureEngine { event in
            if event["type"] as? String == "interruption" { interruptions += 1 }
        }
        let notifications: [(Notification.Name, AnyObject?)] = [
            (UIApplication.didEnterBackgroundNotification, nil),
            (AVCaptureSession.wasInterruptedNotification, engine.session),
            (AVCaptureSession.runtimeErrorNotification, engine.session),
            (AVAudioSession.interruptionNotification, nil),
            (AVAudioSession.mediaServicesWereResetNotification, nil),
        ]
        for (name, sender) in notifications {
            NotificationCenter.default.post(name: name, object: sender)
        }
        // state() runs after the notification handlers on the engine's serial
        // queue, so this checks their actual delivery without a timed sleep.
        let drained = expectation(description: "Idle lifecycle notifications handled")
        engine.state { state in
            XCTAssertEqual(state["recording"] as? Bool, false)
            XCTAssertEqual(state["finishing"] as? Bool, false)
            XCTAssertEqual(state["streamingActive"] as? Bool, false)
            XCTAssertEqual(interruptions, 0)
            drained.fulfill()
        }
        wait(for: [drained], timeout: 10)
        withExtendedLifetime(engine) {}
    }
}
