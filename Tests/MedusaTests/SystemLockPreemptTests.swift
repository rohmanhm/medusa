import AppKit
import XCTest
@testable import Medusa

/// The idle auto-lock on a real lock controller and a real Keep Awake engine,
/// wired the way `AppDelegate` wires them. Only the idle clock, macOS's lock
/// screen, and the event taps are replaced.
final class SystemLockPreemptTests: XCTestCase {
    private var idle: TimeInterval = 0
    private var macOSLockScreenIsUp = false
    private var attempts = 0

    private var tap: FakeInputBlocker!
    private var shield: ShieldController!
    private var keepAwake: KeepAwakeController!
    private var lock: LockController!
    private var preempt: SystemLockPreemptMonitor!

    private let tenMinutes: TimeInterval = 600

    override func setUp() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        UserDefaults.standard.set(true, forKey: AppSettings.Keys.systemLockPreemptEnabled)
        UserDefaults.standard.set(5, forKey: AppSettings.Keys.systemLockPreemptIdleMinutes)
        idle = 0
        macOSLockScreenIsUp = false
        attempts = 0
        tap = FakeInputBlocker()
        shield = ShieldController(frames: { [NSRect(x: -30_000, y: -30_000, width: 40, height: 30)] })
        keepAwake = KeepAwakeController()
        wire(backstop: 0)
    }

    override func tearDown() {
        idle = 0
        preempt.stop()
        preempt.onAutoLock = nil
        shield.hide()
        UserDefaults.standard.removeObject(forKey: AppSettings.Keys.systemLockPreemptEnabled)
        UserDefaults.standard.removeObject(forKey: AppSettings.Keys.systemLockPreemptIdleMinutes)
    }

    private func wire(backstop: TimeInterval) {
        lock = LockController(
            maxLockDuration: backstop,
            tap: tap,
            shield: shield,
            auth: Authenticator(evaluate: FakeAuthDialog().evaluate),
            permissionsGranted: { true },
            keepAwake: keepAwake
        )
        preempt = SystemLockPreemptMonitor(
            idleSeconds: { [unowned self] in self.idle },
            systemScreenIsLocked: { [unowned self] in self.macOSLockScreenIsUp },
            makeChordTap: { _, _ in nil },
            pollInterval: 0.02
        )
        lock.onStateChange = { [unowned self] in self.preempt.medusaLockStateDidChange() }
        keepAwake.onStateChange = { [unowned self] in self.preempt.medusaLockStateDidChange() }
        preempt.isMedusaLocked = { [unowned self] in self.lock.isLocked }
        preempt.isSessionActive = { [unowned self] in self.keepAwake.hasSession }
        preempt.onAutoLock = { [unowned self] in
            self.attempts += 1
            // A runaway loop must fail the test, not exhaust its stack. Input
            // is the one thing that ends it.
            guard self.attempts < 50 else {
                self.idle = 0
                return
            }
            self.lock.lock(forceKeepAwake: true)
        }
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testAnIdleMacIsLockedOnce() {
        idle = tenMinutes

        preempt.start()

        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(lock.isLocked)
    }

    /// The crash of 1 December: four hours into a lock the Backstop let go, the
    /// Mac had been idle all along, and locking it again never returned.
    func testAMacStillIdleWhenTheBackstopLetsGoIsLockedAgain() {
        wire(backstop: 0.2)
        lock.lock()
        idle = tenMinutes
        preempt.start()
        XCTAssertEqual(attempts, 0, "already locked: nothing to do")

        let deadline = Date().addingTimeInterval(2)
        while attempts == 0, Date() < deadline { spin(0.01) }

        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(shield.isShown)
        XCTAssertTrue(tap.isActive)
        XCTAssertEqual(keepAwake.effectiveLevel, .display)
    }

    func testALockThatCannotStartIsNotRetriedInTheSameBreath() {
        tap.startSucceeds = false
        idle = tenMinutes

        preempt.start()

        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(lock.isLocked)
    }

    /// A permission that was taken away fails every lock the same way, and each
    /// failure brings Settings to the front: over an agent's work if it came
    /// back every couple of seconds.
    func testAFailedLockWaitsAnotherIdlePeriodBeforeTheNextTry() {
        tap.startSucceeds = false
        idle = tenMinutes
        preempt.start()

        idle = tenMinutes + 299
        spin(0.1)
        XCTAssertEqual(attempts, 1)

        tap.startSucceeds = true
        idle = tenMinutes + 300
        spin(0.1)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(lock.isLocked)
    }

    func testSomeoneTouchingTheMacClearsAFailedLock() {
        tap.startSucceeds = false
        idle = tenMinutes
        preempt.start()
        tap.startSucceeds = true

        idle = 1
        spin(0.1)
        XCTAssertEqual(attempts, 1)

        idle = 300
        spin(0.1)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(lock.isLocked)
    }

    /// Medusa never covers macOS's own lock screen.
    func testAMacOnItsOwnLockScreenIsLeftAlone() {
        macOSLockScreenIsUp = true
        idle = tenMinutes

        preempt.start()

        XCTAssertEqual(attempts, 0)
        XCTAssertFalse(shield.isShown)

        macOSLockScreenIsUp = false
        spin(0.1)
        XCTAssertTrue(lock.isLocked, "still idle once macOS's lock screen is gone")
    }
}
