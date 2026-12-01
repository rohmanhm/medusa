import AppKit

/// Orchestrates the lock lifecycle: shield overlays, the input tap, the
/// keep-awake assertion, and the unlock authentication flow.
///
/// Two invariants guide everything here:
/// - **Fail open** — if we can't actually block input, never leave a shield up
///   that only *looks* like it's blocking.
/// - **Never trap** — no single misbehaving unlock path may hold the machine
///   hostage. The re-activation fix, the wedge detector, the system-unlock
///   release, and the backstop timer are layered so that "force-shutdown" is
///   never the only way out — without handing a bystander a cheap unlock.
final class LockController {
    private let tap: InputBlocker
    private let shield: ShieldController
    private let auth: Authenticator
    private let permissionsGranted: () -> Bool
    /// The shared Keep Awake engine. The Lock places a Lock hold on it while
    /// engaged and never owns a power assertion itself (ADR-0001).
    private let keepAwake: KeepAwakeController

    /// Absolute backstop. However badly the unlock path misbehaves, the lock
    /// releases itself after this long. Under normal use Touch ID lifts the lock
    /// in seconds and this never fires — it's the dead-man's-switch for the case
    /// where every other recovery somehow fails. Waiting it out is no practical
    /// bypass, so it costs no real security. Nil means "read the user's setting
    /// at lock time"; the test harness passes an explicit short horizon.
    private let maxLockDurationOverride: TimeInterval?
    private var backstop: Timer?

    /// Consecutive "the system couldn't show the auth UI" outcomes. Two in a row
    /// means the dialog is genuinely wedged, so we fail open. User cancels reset
    /// it to zero and never count — otherwise mashing Cancel would pop the lock.
    private var wedgeCount = 0
    private static let wedgeReleaseThreshold = 2

    /// Keep-awake failure is reported at most once per lock so sleep/wake re-arm
    /// doesn't spam the same alert every time the display cycles.
    private var keepAwakeWarned = false

    /// Latched for the current lock session: auto-locks from system-lock preempt
    /// force the power assertion even when the Keep Awake toggle is off.
    private var forceKeepAwakeThisLock = false

    /// Latched from `com.apple.screenIsLocked` / `…Unlocked`. While true, wake
    /// reaffirm is suppressed so we never cover loginwindow — and a subsequent
    /// system unlock releases Medusa entirely (the power-button trap fix).
    private var systemScreenLocked = false

    private(set) var isLocked = false

    /// Reads the agent-mode setting. Latched once per lock (below) so flipping
    /// the setting mid-lock can never leave a see-through shield over a tap
    /// that swallows app input, or the reverse.
    private let agentMode: () -> Bool
    private var agentModeThisLock = false

    /// Agent mode only: an unlock dialog nobody answers is taken down after
    /// this long. A bumped key must not park the dialog — and Medusa's focus —
    /// over the agents' work until the human comes back.
    private let agentAuthTimeout: TimeInterval
    private var authTimeout: Timer?

    /// Agent mode only: captures which app had focus before the unlock dialog
    /// took it, and returns the call that gives it back.
    private let rememberFocus: () -> () -> Void
    private var restoreFocus: (() -> Void)?

    /// True while an AppKit alert is up over the lowered shield. Agent mode
    /// swallows the real mouse, so without this the alert could not be
    /// dismissed until the backstop fired.
    private var shieldLoweredForAlert = false

    /// Notifies observers (the menu bar) that lock state changed.
    var onStateChange: (() -> Void)?

    /// Called when a lock is requested but the tap can't be installed — the
    /// caller surfaces this (usually a permission gap).
    var onLockFailed: (() -> Void)?

    /// Keep-awake was requested but the kernel refused the power assertion. The
    /// lock still holds (input is blocked, shield is up) — only the "display
    /// stays lit" promise is broken. Fired at most once per lock session.
    var onKeepAwakeFailed: (() -> Void)?

    /// - Parameter maxLockDuration: an explicit backstop horizon. The real app
    ///   omits it (each lock reads the configurable setting, default 4 hours);
    ///   the `--auth-test` harness passes a few seconds so the lock can never
    ///   trap the tester.
    ///
    /// The other parameters are the system boundaries (event tap, overlay
    /// windows, LocalAuthentication, TCC). The app takes the defaults.
    init(
        maxLockDuration: TimeInterval? = nil,
        tap: InputBlocker = InputTap(),
        shield: ShieldController = ShieldController(),
        auth: Authenticator = Authenticator(),
        permissionsGranted: @escaping () -> Bool = { Permissions.allGranted },
        keepAwake: KeepAwakeController = KeepAwakeController(),
        agentMode: @escaping () -> Bool = { AppSettings.agentPassThrough },
        agentAuthTimeout: TimeInterval = 60,
        rememberFocus: @escaping () -> () -> Void = LockController.rememberFrontmostApp
    ) {
        self.maxLockDurationOverride = maxLockDuration
        self.tap = tap
        self.shield = shield
        self.auth = auth
        self.permissionsGranted = permissionsGranted
        self.keepAwake = keepAwake
        self.agentMode = agentMode
        self.agentAuthTimeout = agentAuthTimeout
        self.rememberFocus = rememberFocus
    }

    /// Remembers the frontmost app (when it isn't Medusa) and returns the call
    /// that hands focus back to it.
    static let rememberFrontmostApp: () -> () -> Void = {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return {} }
        return {
            guard !app.isTerminated else { return }
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: app)
                app.activate()
            } else {
                app.activate(options: [])
            }
        }
    }

    func toggle() {
        isLocked ? requestUnlock() : lock()
    }

    /// Engage the shield. `forceKeepAwake` is set by system-lock preempt so
    /// forgetful auto-locks always hold the power assertion; manual paths leave
    /// it false and honor the Keep Awake toggle.
    func lock(forceKeepAwake: Bool = false) {
        guard !isLocked else { return }
        guard permissionsGranted() else {
            Log.lock.notice("lock refused: permissions missing")
            onLockFailed?()
            return
        }

        // Arm the shield + tap first so a slow keep-awake alert can never leave
        // the user staring at a black screen that isn't actually blocking input.
        agentModeThisLock = agentMode()
        shield.show(agentMode: agentModeThisLock)
        armTap()
        guard tap.start() else {
            // Fail open: never trap the user behind a non-blocking shield.
            shield.hide()
            agentModeThisLock = false
            Log.lock.error("lock refused: event tap would not start")
            onLockFailed?()
            return
        }

        wedgeCount = 0
        keepAwakeWarned = false
        forceKeepAwakeThisLock = forceKeepAwake
        systemScreenLocked = false
        placeLockHold()

        isLocked = true
        startBackstop()
        startSessionObservers()
        Log.lock.notice(
            "locked forceKeepAwake=\(forceKeepAwake, privacy: .public) agentMode=\(self.agentModeThisLock, privacy: .public)"
        )
        onStateChange?()
    }

    /// Point the tap at this lock: the unlock cue, the latched mode, and the
    /// live "must the real mouse get through" answer agent mode needs per
    /// event — true while the unlock dialog, or an alert of ours, is up.
    private func armTap() {
        tap.onInteraction = { [weak self] in self?.beginAuth() }
        tap.agentMode = agentModeThisLock
        tap.isAuthenticating = { [weak self] in
            guard let self else { return false }
            return self.auth.isAuthenticating || self.shieldLoweredForAlert
        }
    }

    /// Manual unlock request (e.g. from the menu) — routes through the same auth
    /// flow as touching the keyboard/mouse.
    func requestUnlock() {
        guard isLocked else { return }
        beginAuth()
    }

    /// Drop the shield to auth level for a short AppKit interaction (alerts),
    /// then restore full shielding. Auth-in-progress is left alone.
    func withShieldLowered(_ work: () -> Void) {
        guard isLocked else {
            work()
            return
        }
        let wasAuthenticating = auth.isAuthenticating
        if !wasAuthenticating { shield.setAuthMode(true) }
        shieldLoweredForAlert = true
        work()
        shieldLoweredForAlert = false
        if isLocked, !auth.isAuthenticating {
            shield.setAuthMode(false)
        }
    }

    private func beginAuth() {
        // Never fight loginwindow — if macOS owns the lock screen we yielded
        // (shield down, tap stopped). A stale cue must not re-present Medusa auth.
        guard isLocked, !systemScreenLocked else {
            tap.rearm()
            return
        }

        // Dialog already up — leave it alone. The next click/Enter after it
        // dismisses will cue again (InputTap no longer latches across attempts).
        guard !auth.isAuthenticating else {
            // Someone is at the dialog: give them a fresh timeout.
            if agentModeThisLock { startAuthTimeout() }
            return
        }

        if agentModeThisLock {
            // Only the first attempt of a run captures: on a retry Medusa is
            // already frontmost and would otherwise overwrite the real answer.
            if restoreFocus == nil { restoreFocus = rememberFocus() }
            startAuthTimeout()
        }
        shield.setAuthMode(true)
        // Re-front on EVERY attempt, not just the first lock. An accessory
        // (menu-bar) app that isn't frontmost cannot reliably re-present
        // coreauthd's dialog after a cancel — the exact wedge that trapped the
        // machine. Activating first makes the retry dialog actually appear.
        NSApp.activate(ignoringOtherApps: true)
        Log.lock.notice("auth dialog requested")

        auth.authenticate(reason: "unlock your Mac") { [weak self] outcome in
            guard let self, self.isLocked else { return }
            self.stopAuthTimeout()
            // System lock may have taken over mid-evaluate — don't re-raise our UI.
            if self.systemScreenLocked {
                self.tap.rearm()
                return
            }
            let (reaction, nextWedge) = Self.reaction(for: outcome, priorWedge: self.wedgeCount)
            self.wedgeCount = nextWedge
            Log.lock.notice(
                "auth outcome=\(String(describing: outcome), privacy: .public) reaction=\(String(describing: reaction), privacy: .public) wedge=\(nextWedge, privacy: .public)"
            )
            switch reaction {
            case .unlock, .unlockFailOpen:
                self.unlock(because: "auth \(reaction)")

            case .rearmAndStayLocked:
                // Normal: the user backed out or a fingerprint missed. Stay
                // locked and let the next click / Enter summon the dialog again.
                self.shield.setAuthMode(false)
                self.tap.rearm()
                self.returnFocus()

            case .retryAuthSoon:
                // The system took the dialog away. Try once more ourselves; if
                // it happens again, the machine can't show auth — fail open
                // (handled via nextWedge on the subsequent outcome).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.beginAuth()
                }
            }
        }
    }

    /// Bridge `AuthOutcome` → `LockPolicy.AuthReaction` so the controller and the
    /// pure policy harness share one decision table.
    private static func reaction(
        for outcome: AuthOutcome,
        priorWedge: Int
    ) -> (LockPolicy.AuthReaction, Int) {
        switch outcome {
        case .success:
            return (.unlock, 0)
        case .userCanceledOrFailed:
            return (.rearmAndStayLocked, 0)
        case .cannotPresentNow:
            let next = priorWedge + 1
            if next >= wedgeReleaseThreshold {
                return (.unlockFailOpen, next)
            }
            return (.retryAuthSoon, next)
        case .cannotPresentEver:
            return (.unlockFailOpen, priorWedge)
        }
    }

    private func unlock(because reason: String) {
        Log.lock.notice("unlocked: \(reason, privacy: .public)")
        stopBackstop()
        stopSessionObservers()
        stopAuthTimeout()
        auth.reset()
        tap.stop()
        tap.agentMode = false
        agentModeThisLock = false
        shieldLoweredForAlert = false
        shield.hide()
        keepAwake.setLockHold(nil)
        wedgeCount = 0
        keepAwakeWarned = false
        forceKeepAwakeThisLock = false
        systemScreenLocked = false
        isLocked = false
        // Medusa took focus for the unlock dialog; give it back to the app
        // that had it. A no-op unless agent mode captured one.
        returnFocus()
        onStateChange?()
    }

    // MARK: - Sleep / wake / session re-arm / system lock

    /// Sleep, wake, fast-user-switch, and the system lock screen can disable the
    /// event tap, drop the power assertion, leave overlays behind loginwindow,
    /// or — the trap — leave Medusa locked after the human already authenticated
    /// at the system boundary. Observe all of it and route through `LockPolicy`.
    private func startSessionObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(sessionDidBecomeActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(sessionDidResignActive),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )

        // Power-button trap fix: macOS posts these when its own lock screen
        // appears / is dismissed. Without them, a system unlock leaves
        // isLocked=true and the next didWake reaffirms the shield over a
        // session the user already paid for — force-shutdown was the only exit.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(
            self,
            selector: #selector(systemScreenDidLock),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        distributed.addObserver(
            self,
            selector: #selector(systemScreenDidUnlock),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
    }

    private func stopSessionObservers() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func systemDidWake() { handleSessionEvent(.didWake) }
    @objc private func sessionDidBecomeActive() { handleSessionEvent(.sessionDidBecomeActive) }
    @objc private func screensDidWake() { handleSessionEvent(.screensDidWake) }
    @objc private func systemWillSleep() { handleSessionEvent(.willSleep) }
    @objc private func screensDidSleep() { handleSessionEvent(.screensDidSleep) }
    @objc private func sessionDidResignActive() { handleSessionEvent(.sessionDidResignActive) }
    @objc private func systemScreenDidLock() {
        // Distributed notifications can arrive off the main thread; hop first.
        DispatchQueue.main.async { [weak self] in self?.handleSessionEvent(.systemScreenDidLock) }
    }
    @objc private func systemScreenDidUnlock() {
        DispatchQueue.main.async { [weak self] in self?.handleSessionEvent(.systemScreenDidUnlock) }
    }

    func handleSessionEvent(_ event: LockPolicy.SessionEvent) {
        // Latch the system-lock flag before consulting policy so a wake that
        // races with screenIsLocked sees the right state.
        switch event {
        case .systemScreenDidLock:
            systemScreenLocked = true
        case .systemScreenDidUnlock:
            systemScreenLocked = false
        case .didWake, .screensDidWake, .sessionDidBecomeActive,
             .willSleep, .screensDidSleep, .sessionDidResignActive:
            break
        }

        let reaction = LockPolicy.sessionReaction(
            event: event,
            isLocked: isLocked,
            systemScreenLocked: systemScreenLocked
        )
        if isLocked {
            Log.lock.notice(
                "event=\(String(describing: event), privacy: .public) reaction=\(String(describing: reaction), privacy: .public) authInFlight=\(self.auth.isAuthenticating, privacy: .public)"
            )
        }
        switch reaction {
        case .release:
            unlock(because: "system unlock")
        case .reaffirm:
            reaffirmLock()
        case .cancelAuth:
            cancelAuth()
        case .yield:
            yieldToSystemLock()
        case .ignore:
            break
        }
    }

    /// macOS's lock screen is up. Get completely out of its way — hide every
    /// shield and tear down the key-swallowing tap — while remaining notionally
    /// locked so `systemScreenDidUnlock` still releases us (never-trap).
    ///
    /// The previous "ignore" path only skipped reaffirm; the shield stayed at
    /// `CGShieldingWindowLevel` and the tap kept eating keystrokes, so the
    /// loginwindow password field was unreachable and force-shutdown was the
    /// only exit. That must never happen again.
    private func yieldToSystemLock() {
        guard isLocked else { return }
        stopAuthTimeout()
        restoreFocus = nil
        auth.reset()
        // Stop, don't just rearm: a live session tap can still interfere with
        // loginwindow input even when Secure Event Input is supposed to bypass it.
        tap.stop()
        // Hide, don't drop to auth level: auth level is still above the desktop
        // and can race loginwindow. Gone is the only safe z-order.
        shield.hide()
        // Stay "locked" for session purposes (system unlock runs the full
        // unlock() path) and keep the work running, but stop holding the
        // display on: there is no Shield to show under the macOS lock screen.
        placeLockHold()
    }

    /// Place, re-level, or withdraw the Lock hold to match the current state.
    /// Safe to repeat.
    private func placeLockHold() {
        let level = LockPolicy.lockHoldLevel(
            holdKeepAwake: LockPolicy.shouldHoldKeepAwake(
                forceKeepAwake: forceKeepAwakeThisLock,
                keepAwakeSetting: AppSettings.keepAwake
            ),
            yielded: systemScreenLocked
        )
        reportKeepAwakeFailureIfNeeded(held: keepAwake.setLockHold(level))
    }

    /// Take the auth dialog down on the way into sleep. The lock stays up and
    /// the next key or click presents a new dialog.
    private func cancelAuth() {
        guard isLocked, auth.isAuthenticating else { return }
        stopAuthTimeout()
        auth.reset()
        shield.setAuthMode(false)
        tap.rearm()
        returnFocus()
    }

    // MARK: - Agent mode

    private func startAuthTimeout() {
        stopAuthTimeout()
        guard agentAuthTimeout > 0 else { return }
        let timer = Timer(timeInterval: agentAuthTimeout, repeats: false) { [weak self] _ in
            guard let self, self.isLocked, self.auth.isAuthenticating else { return }
            Log.lock.notice("auth dialog unanswered — taken down so agents keep the screen")
            self.cancelAuth()
        }
        RunLoop.main.add(timer, forMode: .common)
        authTimeout = timer
    }

    private func stopAuthTimeout() {
        authTimeout?.invalidate()
        authTimeout = nil
    }

    /// Hand keyboard focus back to the app that had it before the unlock
    /// dialog. A no-op outside agent mode (nothing was captured).
    private func returnFocus() {
        let restore = restoreFocus
        restoreFocus = nil
        restore?()
    }

    /// Re-hold the keep-awake assertion, re-enable the tap, and re-front the
    /// shields. Safe to call spuriously — every step is idempotent while
    /// locked. Must never run while the system lock screen owns the display
    /// (policy returns `.ignore` in that case).
    ///
    /// An auth dialog that is up is left alone. The key press that wakes a
    /// dark display also summons the dialog, so resetting here (as this once
    /// did) killed the dialog the user had just asked for.
    private func reaffirmLock() {
        guard isLocked, !systemScreenLocked else { return }
        placeLockHold()
        // After a yield the tap is fully stopped and shields are gone. A normal
        // reaffirm (display sleep without system lock) only needs ensureEnabled /
        // orderFront; if we somehow reaffirm with nothing installed, re-arm from
        // scratch so the lock is real again rather than a hollow isLocked flag.
        if !tap.isActive {
            armTap()
            if !tap.start() {
                // Can't block input — fail open rather than pretend.
                unlock(because: "event tap would not restart")
                onLockFailed?()
                return
            }
        } else {
            tap.ensureEnabled()
        }
        if !shield.isShown {
            shield.show(agentMode: agentModeThisLock)
        } else {
            shield.reaffirm()
        }
    }

    private func reportKeepAwakeFailureIfNeeded(held: Bool) {
        guard !held, !keepAwakeWarned else { return }
        keepAwakeWarned = true
        // Async so the lock path finishes arming before any modal UI runs.
        DispatchQueue.main.async { [weak self] in
            self?.onKeepAwakeFailed?()
        }
    }

    // MARK: - Backstop

    private func startBackstop() {
        stopBackstop()
        let duration = maxLockDurationOverride ?? AppSettings.backstopDuration
        // "Never" (0) skips the timer; the wedge detector and fail-open paths
        // still guarantee the lock can't trap.
        guard duration > 0 else { return }
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            self?.unlock(because: "backstop")
        }
        RunLoop.main.add(timer, forMode: .common)
        backstop = timer
    }

    private func stopBackstop() {
        backstop?.invalidate()
        backstop = nil
    }
}
