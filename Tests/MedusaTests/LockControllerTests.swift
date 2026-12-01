import AppKit
import LocalAuthentication
import XCTest
@testable import Medusa

final class FakeInputBlocker: InputBlocker {
    var onInteraction: (() -> Void)?
    private(set) var isActive = false
    var startSucceeds = true
    var agentMode = false
    var isAuthenticating: (() -> Bool)?

    func start() -> Bool {
        isActive = startSucceeds
        return startSucceeds
    }

    func stop() { isActive = false }
    func rearm() {}
    func ensureEnabled() {}

    func cue() { onInteraction?() }
}

/// Stands in for the system Touch ID / password dialog.
final class FakeAuthDialog {
    private(set) var presented = 0
    private(set) var cancelled = 0
    private var reply: ((Bool, Error?) -> Void)?

    var isUp: Bool { reply != nil }

    func evaluate(reason: String, reply: @escaping (Bool, Error?) -> Void) -> () -> Void {
        presented += 1
        self.reply = reply
        return { [unowned self] in
            cancelled += 1
            answer(success: false, error: .appCancel)
        }
    }

    func answer(success: Bool, error: LAError.Code? = nil) {
        let reply = self.reply
        self.reply = nil
        reply?(success, error.map { LAError($0) })
    }
}

final class LockControllerTests: XCTestCase {
    private let authLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    private let lockedLevel = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))

    private var tap: FakeInputBlocker!
    private var dialog: FakeAuthDialog!
    private var shield: ShieldController!
    private var keepAwake: KeepAwakeController!
    private var lock: LockController!

    override func setUp() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        tap = FakeInputBlocker()
        dialog = FakeAuthDialog()
        shield = ShieldController(frames: { [NSRect(x: -30_000, y: -30_000, width: 40, height: 30)] })
        keepAwake = KeepAwakeController()
        lock = LockController(
            tap: tap,
            shield: shield,
            auth: Authenticator(evaluate: dialog.evaluate),
            permissionsGranted: { true },
            keepAwake: keepAwake
        )
    }

    override func tearDown() {
        dialog.answer(success: true)
        spin()
        shield.hide()
    }

    /// Lets the auth reply hop to the main queue, and timers fire.
    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testWakeEventsLeaveAFreshAuthDialogUp() {
        lock.lock()
        tap.cue()
        XCTAssertEqual(dialog.presented, 1)

        for event in [LockPolicy.SessionEvent.screensDidWake, .didWake, .sessionDidBecomeActive] {
            lock.handleSessionEvent(event)
            spin()

            XCTAssertEqual(dialog.cancelled, 0, "\(event)")
            XCTAssertTrue(dialog.isUp, "\(event)")
            XCTAssertEqual(shield.windowLevels, [authLevel], "\(event)")
        }
    }

    func testGoingToSleepTakesTheDialogDownAndTheNextCueBringsItBack() {
        for event in [LockPolicy.SessionEvent.screensDidSleep, .willSleep, .sessionDidResignActive] {
            setUp()
            lock.lock()
            tap.cue()

            lock.handleSessionEvent(event)
            spin()

            XCTAssertTrue(lock.isLocked, "\(event)")
            XCTAssertEqual(dialog.cancelled, 1, "\(event)")
            XCTAssertEqual(shield.windowLevels, [lockedLevel], "\(event)")

            lock.handleSessionEvent(.didWake)
            tap.cue()
            XCTAssertEqual(dialog.presented, 2, "\(event)")
            XCTAssertEqual(shield.windowLevels, [authLevel], "\(event)")
            tearDown()
        }
    }

    func testCancelKeepsTheLockAndTheNextCueBringsTheDialogBack() {
        lock.lock()
        tap.cue()

        dialog.answer(success: false, error: .userCancel)
        spin()

        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        tap.cue()
        XCTAssertEqual(dialog.presented, 2)
    }

    func testAuthenticatingUnlocks() {
        lock.lock()
        tap.cue()

        dialog.answer(success: true)
        spin()

        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(shield.isShown)
        XCTAssertFalse(tap.isActive)
    }

    func testSystemLockYieldsAndSystemUnlockReleases() {
        lock.lock()
        tap.cue()

        lock.handleSessionEvent(.systemScreenDidLock)

        XCTAssertTrue(lock.isLocked)
        XCTAssertFalse(shield.isShown)
        XCTAssertFalse(tap.isActive)
        XCTAssertEqual(dialog.cancelled, 1)

        lock.handleSessionEvent(.didWake)
        XCTAssertFalse(shield.isShown)

        lock.handleSessionEvent(.systemScreenDidUnlock)
        XCTAssertFalse(lock.isLocked)
    }

    func testTwoSystemCancelsInARowFailOpen() {
        lock.lock()
        tap.cue()

        dialog.answer(success: false, error: .systemCancel)
        spin(0.45)
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(dialog.presented, 2)

        dialog.answer(success: false, error: .systemCancel)
        spin()
        XCTAssertFalse(lock.isLocked)
    }

    func testLockFailsOpenWhenInputCannotBeBlocked() {
        var failures = 0
        lock.onLockFailed = { failures += 1 }
        tap.startSucceeds = false

        lock.lock()

        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(shield.isShown)
        XCTAssertEqual(failures, 1)
    }

    func testALockThatKeepsTheMacAwakeHoldsTheDisplayOnAndLetsGoOnUnlock() {
        lock.lock(forceKeepAwake: true)
        XCTAssertEqual(keepAwake.effectiveLevel, .display)

        tap.cue()
        dialog.answer(success: true)
        spin()

        XCTAssertNil(keepAwake.effectiveLevel)
    }

    func testTheLockLetsTheDisplaySleepWhileTheSystemLockScreenIsUp() {
        lock.lock(forceKeepAwake: true)

        lock.handleSessionEvent(.systemScreenDidLock)
        XCTAssertEqual(keepAwake.effectiveLevel, .system)

        lock.handleSessionEvent(.systemScreenDidUnlock)
        XCTAssertNil(keepAwake.effectiveLevel)
    }

    // MARK: Agent mode — AI apps keep working behind the lock

    private var focusCaptured = 0
    private var focusRestored = 0

    private func makeAgentLock(
        authTimeout: TimeInterval = 30,
        agentMode: @escaping () -> Bool = { true }
    ) -> LockController {
        focusCaptured = 0
        focusRestored = 0
        return LockController(
            tap: tap,
            shield: shield,
            auth: Authenticator(evaluate: dialog.evaluate),
            permissionsGranted: { true },
            keepAwake: keepAwake,
            agentMode: agentMode,
            agentAuthTimeout: authTimeout,
            rememberFocus: { [unowned self] in
                self.focusCaptured += 1
                return { self.focusRestored += 1 }
            }
        )
    }

    func testAClassicLockKeepsTheShieldAbsorbingClicks() {
        lock.lock()

        XCTAssertFalse(tap.agentMode)
        XCTAssertEqual(shield.windowsPassClicksThrough, [false])
        XCTAssertEqual(shield.windowsAreSeeThrough, [false])
    }

    func testAnAgentModeLockLetsAppsClickThroughAndTellsTheTap() {
        let lock = makeAgentLock()
        lock.lock()

        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(tap.agentMode)
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertEqual(shield.windowsAreSeeThrough, [true])
        XCTAssertEqual(tap.isAuthenticating?(), false)
    }

    func testAnAgentModeUnlockAttemptAbsorbsClicksUntilTheHumanBacksOut() {
        let lock = makeAgentLock()
        lock.lock()

        tap.cue()
        XCTAssertEqual(dialog.presented, 1)
        XCTAssertEqual(tap.isAuthenticating?(), true)
        XCTAssertEqual(shield.windowsPassClicksThrough, [false])

        dialog.answer(success: false, error: .userCancel)
        spin()

        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(tap.isAuthenticating?(), false)
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        // The app the agent was typing into gets its keyboard focus back.
        XCTAssertEqual(focusCaptured, 1)
        XCTAssertEqual(focusRestored, 1)
    }

    /// A bumped key must not park the auth dialog over the agents' work forever.
    func testAnAgentModeAuthDialogNobodyAnswersTimesOutAndHandsTheScreenBack() {
        let lock = makeAgentLock(authTimeout: 0.1)
        lock.lock()

        tap.cue()
        XCTAssertEqual(dialog.presented, 1)
        spin(0.4)

        XCTAssertEqual(dialog.cancelled, 1)
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertEqual(focusRestored, 1)

        // The next real key still summons a fresh dialog.
        tap.cue()
        XCTAssertEqual(dialog.presented, 2)
    }

    func testAClassicAuthDialogNeverTimesOut() {
        let lock = makeAgentLock(authTimeout: 0.1, agentMode: { false })
        lock.lock()

        tap.cue()
        spin(0.4)

        XCTAssertEqual(dialog.cancelled, 0)
        XCTAssertTrue(dialog.isUp)
        // Classic mode never captures or moves focus.
        XCTAssertEqual(focusCaptured, 0)
    }

    func testAnAgentModeUnlockReleasesEverythingAndHandsFocusBack() {
        let lock = makeAgentLock()
        lock.lock()

        tap.cue()
        dialog.answer(success: true)
        spin()

        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(shield.isShown)
        XCTAssertFalse(tap.isActive)
        XCTAssertFalse(tap.agentMode)
        // Medusa took focus for the dialog; the agent's app gets it back.
        XCTAssertEqual(focusRestored, 1)
    }

    /// Agent mode swallows the real mouse, so an alert of ours (keep-awake
    /// failed) must open the same door the unlock dialog does — otherwise it
    /// could not be dismissed until the backstop fired.
    func testAnAlertOverAnAgentModeLockCanBeClicked() {
        let lock = makeAgentLock()
        lock.lock()
        XCTAssertEqual(tap.isAuthenticating?(), false)

        lock.withShieldLowered {
            XCTAssertEqual(tap.isAuthenticating?(), true)
            XCTAssertEqual(shield.windowsPassClicksThrough, [false])
        }

        XCTAssertEqual(tap.isAuthenticating?(), false)
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertTrue(lock.isLocked)
    }

    /// A real key or click while the dialog is up means someone is there.
    func testRealInputAtTheDialogRestartsTheAgentModeTimeout() {
        let lock = makeAgentLock(authTimeout: 0.6)
        lock.lock()

        tap.cue()
        spin(0.4)
        tap.cue()
        spin(0.4)
        XCTAssertEqual(dialog.cancelled, 0, "0.8 s in, but the second cue restarted the 0.6 s timeout")
        XCTAssertTrue(dialog.isUp)

        spin(0.6)
        XCTAssertEqual(dialog.cancelled, 1)
    }

    /// The mode is latched per lock: flipping the setting mid-lock must not
    /// leave a see-through shield over a tap that swallows app input.
    func testTheModeIsLatchedForTheWholeLock() {
        var agentMode = true
        let lock = makeAgentLock(agentMode: { agentMode })
        lock.lock()
        agentMode = false

        // Force the full re-arm path a wake takes when the tap and the shield
        // were torn down: both must come back in the latched mode, not the
        // setting's current value.
        tap.stop()
        tap.agentMode = false
        shield.hide()
        lock.handleSessionEvent(.didWake)
        spin()

        XCTAssertTrue(tap.isActive)
        XCTAssertTrue(tap.agentMode)
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertEqual(shield.windowsAreSeeThrough, [true])
    }
}
