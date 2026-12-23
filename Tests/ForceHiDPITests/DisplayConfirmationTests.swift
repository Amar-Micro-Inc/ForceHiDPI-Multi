import AppKit
import XCTest
@testable import ForceHiDPI

final class DisplayConfirmationTests: XCTestCase {
    func testPreviewPrecedesConfirmationAndKeepSkipsAnotherRestore() {
        var steps: [String] = []
        let decision = DisplayConfirmation.review(restoreWindows: {
            steps.append("restore")
            return true
        }, ask: {
            steps.append("ask")
            return true
        })
        XCTAssertEqual(steps, ["restore", "ask"])
        XCTAssertEqual(decision, .keep(windowsRestored: true))
    }

    func testMissingAccessStillAsksAndAllowsDeferredRestore() {
        XCTAssertEqual(DisplayConfirmation.review(restoreWindows: { false }, ask: { true }),
                       .keep(windowsRestored: false))
    }

    func testRevertWinsRegardlessOfPreview() {
        for restored in [true, false] {
            XCTAssertEqual(DisplayConfirmation.review(restoreWindows: { restored }, ask: { false }), .revert)
        }
    }

    @MainActor func testPopupLevelsAndRepositioning() throws {
        _ = NSApplication.shared
        let visible = try XCTUnwrap(NSScreen.screens.first?.visibleFrame)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        PopupPresentation.configure(window)
        XCTAssertEqual(window.level, .floating)
        window.setFrameOrigin(visible.origin)
        PopupPresentation.center(window)
        XCTAssertEqual(window.frame.midX, visible.midX, accuracy: 0.5)
        XCTAssertEqual(window.frame.midY, visible.midY, accuracy: 0.5)

        let prompt = DisplayTrialPrompt(restoringGroup: false)
        PopupPresentation.configure(prompt.window, modal: true)
        XCTAssertEqual(prompt.window.level, .modalPanel)
        XCTAssertFalse(prompt.window.hidesOnDeactivate)
        XCTAssertTrue(prompt.window.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertTrue(prompt.window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    func testTrialCentersOnVisibleFrameAfterScreenChange() {
        for screen in [CGRect(x: -3840, y: 44, width: 3840, height: 2087),
                       CGRect(x: 0, y: 0, width: 640, height: 450)] {
            let frame = PopupPresentation.centered(CGSize(width: 608, height: 340), in: screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.midX, screen.midX, accuracy: 0.5)
            XCTAssertEqual(frame.midY, screen.midY, accuracy: 0.5)
        }
    }

    func testCountdownUsesElapsedTimeAndRoundsUp() {
        let start = ContinuousClock.now
        let trial = DisplayConfirmation(now: start)
        XCTAssertEqual(trial.secondsRemaining(at: start), 30)
        XCTAssertEqual(trial.secondsRemaining(at: start + .milliseconds(250)), 30)
        XCTAssertEqual(trial.secondsRemaining(at: start + .seconds(13)), 17)
        XCTAssertEqual(trial.secondsRemaining(at: start + .milliseconds(29999)), 1)
        XCTAssertEqual(trial.secondsRemaining(at: start + .seconds(30)), 0)
        XCTAssertEqual(trial.secondsRemaining(at: start + .seconds(90)), 0)
        XCTAssertEqual(DisplayConfirmation.countdownText(17), "Reverting in 17 seconds")
        XCTAssertEqual(DisplayConfirmation.countdownText(1), "Reverting in 1 second")
    }

    func testOnlyExplicitKeepBeforeDeadlineCanAcceptAReadyLayout() {
        let start = ContinuousClock.now
        let trial = DisplayConfirmation(now: start)
        XCTAssertTrue(trial.accepts(keep: true, ready: true, at: start + .milliseconds(29999)))
        XCTAssertFalse(trial.accepts(keep: true, ready: true, at: start + .seconds(30)))
        XCTAssertFalse(trial.accepts(keep: false, ready: true, at: start))
        XCTAssertFalse(trial.accepts(keep: true, ready: false, at: start))
        XCTAssertFalse(trial.accepts(keep: true, ready: true, at: start + .seconds(300)))
    }
}
