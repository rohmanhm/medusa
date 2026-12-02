import AppKit
import LocalAuthentication
import XCTest
@testable import Medusa

final class FakeInputBlocker: InputBlocker {
    var onInteraction: (() -> Void)?
    private(set) var isActive = false
    var startSucceeds = true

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

    /// The idle monitor answers every keep-awake change by asking whether this
    /// Mac still needs locking. Hearing about the Lock hold while the lock
    /// still read as open made it lock again, inside the first lock, until the
    /// stack ran out.
    func testTheLockIsAlreadyOnWhenItsHoldIsAnnounced() {
        var lockedWhenAnnounced: [Bool] = []
        keepAwake.onStateChange = { [unowned self] in lockedWhenAnnounced.append(self.lock.isLocked) }

        lock.lock(forceKeepAwake: true)

        XCTAssertEqual(lockedWhenAnnounced, [true])
    }

    func testALockThatCanNoLongerBlockInputSaysItFailed() {
        var failures = 0
        lock.onLockFailed = { failures += 1 }
        lock.lock()
        tap.stop()
        tap.startSucceeds = false

        lock.handleSessionEvent(.didWake)

        XCTAssertFalse(lock.isLocked)
        XCTAssertEqual(failures, 1)
    }

    /// The idle lock can put that same lock straight back on, with a tap that
    /// works. Saying it failed would bring up Settings on a locked Mac.
    func testALockThatIsStraightBackOnHasNotFailed() {
        var failures = 0
        lock.onLockFailed = { failures += 1 }
        lock.lock()
        tap.stop()
        tap.startSucceeds = false
        lock.onStateChange = { [unowned self] in
            self.tap.startSucceeds = true
            if !self.lock.isLocked { self.lock.lock(forceKeepAwake: true) }
        }

        lock.handleSessionEvent(.didWake)

        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(failures, 0)
        lock.onStateChange = nil
        lock.handleSessionEvent(.systemScreenDidUnlock)
    }
}
