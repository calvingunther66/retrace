import AppKit
import Darwin
import XCTest
@testable import Retrace

@MainActor
final class QuitConfirmationPresentationTests: XCTestCase {
    private func quitEvent(reason: OSType? = nil, asAttribute: Bool = true) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        if let reason {
            let descriptor = NSAppleEventDescriptor(enumCode: reason)
            if asAttribute {
                event.setAttribute(descriptor, forKeyword: kAEQuitReason)
            } else {
                event.setParam(descriptor, forKeyword: kAEQuitReason)
            }
        }
        return event
    }

    func testSystemQuitSkipsConfirmation() {
        for reason in [kAEShutDown, kAERestart, kAEReallyLogOut] {
            XCTAssertTrue(AppDelegate.isSystemQuit(quitEvent(reason: reason)))
            XCTAssertTrue(AppDelegate.isSystemQuit(quitEvent(reason: reason, asAttribute: false)))
        }
    }

    func testManualAndUnrecognizedQuitsStillAsk() {
        XCTAssertFalse(AppDelegate.isSystemQuit(nil))
        XCTAssertFalse(AppDelegate.isSystemQuit(quitEvent()))
        XCTAssertFalse(AppDelegate.isSystemQuit(quitEvent(reason: kAEQuitAll)))
        XCTAssertFalse(AppDelegate.isSystemQuit(quitEvent(reason: 123)))
    }

    func testCancelledShutdownStopsSkippingConfirmation() {
        let announcedAt = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(AppDelegate.isSystemPoweringOff(
            quitEvent: nil, announcedAt: announcedAt, now: announcedAt.addingTimeInterval(5)
        ))
        let later = announcedAt.addingTimeInterval(AppDelegate.systemPowerOffAnnouncementLifetime)
        XCTAssertFalse(AppDelegate.isSystemPoweringOff(quitEvent: nil, announcedAt: announcedAt, now: later))
        XCTAssertFalse(AppDelegate.isSystemPoweringOff(quitEvent: quitEvent(), announcedAt: announcedAt, now: later))
        // A slow but real shutdown is still recognised by its quit event.
        XCTAssertTrue(AppDelegate.isSystemPoweringOff(
            quitEvent: quitEvent(reason: kAEShutDown), announcedAt: announcedAt, now: later
        ))
    }

    func testDashboardCloseSideEffectsRunWhenAppIsNotTerminating() {
        XCTAssertTrue(
            DashboardWindowController.shouldPerformCloseSideEffects(
                isApplicationTerminating: false
            )
        )
    }

    func testDashboardCloseSideEffectsSkipWhenAppIsTerminating() {
        XCTAssertFalse(
            DashboardWindowController.shouldPerformCloseSideEffects(
                isApplicationTerminating: true
            )
        )
    }

    func testPreferredQuitConfirmationAnchorWindowPrefersVisibleKeyWindow() {
        let keyWindow = StubQuitConfirmationWindow(isVisible: true)
        let mainWindow = StubQuitConfirmationWindow(isVisible: true)

        let anchor = AppDelegate.preferredQuitConfirmationAnchorWindow(
            keyWindow: keyWindow,
            mainWindow: mainWindow
        )

        XCTAssertTrue(anchor === keyWindow)
    }

    func testPreferredQuitConfirmationAnchorWindowFallsBackToVisibleMainWindow() {
        let hiddenKeyWindow = StubQuitConfirmationWindow(isVisible: false)
        let mainWindow = StubQuitConfirmationWindow(isVisible: true)

        let anchor = AppDelegate.preferredQuitConfirmationAnchorWindow(
            keyWindow: hiddenKeyWindow,
            mainWindow: mainWindow
        )

        XCTAssertTrue(anchor === mainWindow)
    }

    func testPreferredQuitConfirmationAnchorWindowRejectsMiniaturizedWindow() {
        let miniaturizedWindow = StubQuitConfirmationWindow(isVisible: true, isMiniaturized: true)

        let anchor = AppDelegate.preferredQuitConfirmationAnchorWindow(
            keyWindow: nil,
            mainWindow: miniaturizedWindow
        )

        XCTAssertNil(anchor)
    }

    func testQuitConfirmationAlertDoesNotOfferDontAskAgain() {
        let alert = AppDelegate.makeQuitConfirmationAlert(applicationIcon: nil)

        XCTAssertFalse(alert.showsSuppressionButton)
        XCTAssertEqual(alert.buttons.map(\.title), [
            "Quit Retrace",
            "Run Retrace in Background",
            "Cancel"
        ])
    }

    func testFreshLaunchActivatesExistingInstanceWhenMatchingRunningAppExistsEvenIfLockWasAcquired() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .fresh,
                lockResult: .acquired(descriptor: 42, attempts: 1),
                matchingRunningAppDetected: true
            ),
            .activateExistingInstanceAndExitDuplicate
        )
    }

    func testFreshLaunchActivatesExistingInstanceWhenLockIsHeldByAnotherProcess() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .fresh,
                lockResult: .failedHeldByAnotherProcess(attempts: 1),
                matchingRunningAppDetected: false
            ),
            .activateExistingInstanceAndExitDuplicate
        )
    }

    func testRelaunchContinuesAfterLockError() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .relaunch,
                lockResult: .failedError(code: EIO, attempts: 30),
                matchingRunningAppDetected: true
            ),
            .continueLaunch
        )
    }

    func testRelaunchActivatesExistingInstanceWhenLockIsHeldByAnotherProcess() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .relaunch,
                lockResult: .failedHeldByAnotherProcess(attempts: 30),
                matchingRunningAppDetected: false
            ),
            .activateExistingInstanceAndExitDuplicate
        )
    }

    func testFreshLaunchActivatesExistingInstanceWhenLockErrorOccursAndMatchExists() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .fresh,
                lockResult: .failedError(code: EIO, attempts: 1),
                matchingRunningAppDetected: true
            ),
            .activateExistingInstanceAndExitDuplicate
        )
    }

    func testFreshLaunchFailsClosedWhenLockErrorOccursWithoutMatch() {
        XCTAssertEqual(
            AppDelegate.launchGateAction(
                mode: .fresh,
                lockResult: .failedError(code: EIO, attempts: 1),
                matchingRunningAppDetected: false
            ),
            .exitDueToLockFailure
        )
    }

    func testTerminateActionWaitsForFlushInProgress() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: true,
                isTerminationFlushInProgress: true,
                isTerminationDecisionInProgress: false,
                bypassQuitConfirmationPromptOnce: false
            ),
            .waitForInFlightFlush
        )
    }

    func testTerminateActionBypassesConfirmationForSystemPowerOff() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: true,
                isTerminationFlushInProgress: false,
                isTerminationDecisionInProgress: false,
                bypassQuitConfirmationPromptOnce: false
            ),
            .flushForSystemPowerOff
        )
    }

    func testTerminateActionPrefersPowerOffOverPendingDecision() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: true,
                isTerminationFlushInProgress: false,
                isTerminationDecisionInProgress: true,
                bypassQuitConfirmationPromptOnce: false
            ),
            .flushForSystemPowerOff
        )
    }

    func testTerminateActionWaitsForInFlightDecision() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: false,
                isTerminationFlushInProgress: false,
                isTerminationDecisionInProgress: true,
                bypassQuitConfirmationPromptOnce: false
            ),
            .waitForInFlightDecision
        )
    }

    func testTerminateActionFlushesWhenBypassRequestedOnce() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: false,
                isTerminationFlushInProgress: false,
                isTerminationDecisionInProgress: false,
                bypassQuitConfirmationPromptOnce: true
            ),
            .flushSkippingConfirmation
        )
    }

    func testTerminateActionPresentsConfirmationByDefault() {
        XCTAssertEqual(
            AppDelegate.terminateAction(
                systemIsPoweringOff: false,
                isTerminationFlushInProgress: false,
                isTerminationDecisionInProgress: false,
                bypassQuitConfirmationPromptOnce: false
            ),
            .presentConfirmation
        )
    }
}

private final class StubQuitConfirmationWindow: NSWindow {
    private let stubVisible: Bool
    private let stubMiniaturized: Bool

    init(isVisible: Bool, isMiniaturized: Bool = false) {
        self.stubVisible = isVisible
        self.stubMiniaturized = isMiniaturized
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
    }

    override var isVisible: Bool {
        stubVisible
    }

    override var isMiniaturized: Bool {
        stubMiniaturized
    }
}
