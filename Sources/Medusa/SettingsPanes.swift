import Sparkle
import SwiftUI

/// Explanatory text under a settings section, laid out leading and at its
/// full height. On macOS 27 a bare `Text` footer in a grouped form is
/// trailing-aligned and cut after a line or two ("…drives Quick start (rig…").
struct SettingsFooter: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - General

struct GeneralPane: View {
    var updater: UpdaterController?

    @AppStorage(AppSettings.Keys.lockOnLaunch) private var lockOnLaunch = false
    @AppStorage(AppSettings.Keys.backstopMinutes) private var backstopMinutes = 240
    @AppStorage(AppSettings.Keys.agentPassThrough) private var agentPassThrough = false
    @AppStorage(AppSettings.Keys.agentBlurScreen) private var agentBlurScreen = false
    @AppStorage(AppSettings.Keys.systemLockPreemptEnabled) private var systemLockPreempt = false
    @AppStorage(AppSettings.Keys.systemLockPreemptIdleMinutes) private var preemptIdleMinutes = 5

    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var loginItemError: String?

    private static let backstopChoices: [(minutes: Int, label: String)] = [
        (240, "4 hours"),
        (120, "2 hours"),
        (60, "1 hour"),
        (30, "30 minutes"),
        (15, "15 minutes"),
        (0, "Never")
    ]

    private static let preemptIdleChoices: [(minutes: Int, label: String)] = [
        (1, "1 minute"),
        (2, "2 minutes"),
        (5, "5 minutes"),
        (10, "10 minutes"),
        (15, "15 minutes")
    ]

    var body: some View {
        Form {
            Section {
                Toggle("Launch Medusa at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { enabled in
                        guard enabled != LoginItem.isEnabled else { return }
                        if let failure = LoginItem.setEnabled(enabled) {
                            loginItemError = failure
                            launchAtLogin = LoginItem.isEnabled
                        } else {
                            loginItemError = nil
                        }
                    }
                Toggle("Lock as soon as Medusa starts", isOn: $lockOnLaunch)
            } header: {
                Text("Startup")
            } footer: {
                if let loginItemError {
                    SettingsFooter("Couldn't update the login item: \(loginItemError)")
                        .foregroundStyle(.red)
                }
            }

            Section {
                LabeledContent("Lock or unlock") { ShortcutRecorder() }
            } header: {
                Text("Keyboard Shortcut")
            } footer: {
                SettingsFooter("Works from any app. Click the shortcut, then type a new key combination.")
            }

            Section {
                Toggle("Let AI apps keep working while locked", isOn: $agentPassThrough)
                Toggle("Blur the screen while locked", isOn: $agentBlurScreen)
                    .disabled(!agentPassThrough)
            } header: {
                Text("AI Agents")
            } footer: {
                SettingsFooter("When on, the lock stops your real keyboard and mouse but lets "
                    + "apps type, click and see the screen, so an AI agent driving the Mac "
                    + "keeps going. The lock screen becomes see-through with a small badge "
                    + "instead of the black shield. Any app on this Mac can send input in "
                    + "this mode — Medusa is an input shield, not a security boundary. "
                    + "The blur hides the screen from people nearby; the overlay is marked as "
                    + "excluded from screen capture, so agents normally still see the "
                    + "screen sharp (this depends on how an app captures the screen). "
                    + "Applies from the next lock.")
            }

            Section {
                Toggle("Engage Medusa when idle", isOn: $systemLockPreempt)
                    .onChange(of: systemLockPreempt) { enabled in
                        // Re-arm the one-shot race-loss warning when the user
                        // deliberately turns the feature back on.
                        if enabled {
                            AppSettings.systemLockPreemptWarned = false
                        }
                    }
                Picker("Engage after", selection: $preemptIdleMinutes) {
                    ForEach(Self.preemptIdleChoices, id: \.minutes) { choice in
                        Text(choice.label).tag(choice.minutes)
                    }
                }
                .disabled(!systemLockPreempt)
            } header: {
                Text("Auto-Lock")
            } footer: {
                SettingsFooter("When on, Medusa locks itself after this much idle time (and "
                    + "best-effort on ⌃⌘Q) so long work keeps running under the shield. "
                    + "Set the idle time shorter than your display sleep so Medusa wins "
                    + "the race. Does not replace the macOS lock screen — if the system "
                    + "locks first, Medusa stays out of the way. Auto-locks always keep "
                    + "the Mac awake for that session.")
            }

            Section {
                Picker("Fail-safe auto-unlock", selection: $backstopMinutes) {
                    ForEach(Self.backstopChoices, id: \.minutes) { choice in
                        Text(choice.label).tag(choice.minutes)
                    }
                }
            } header: {
                Text("Safety")
            } footer: {
                SettingsFooter("Dead-man's switch: if unlock ever wedges, Medusa releases itself "
                    + "after this long so you're never trapped. Defaults to 4 hours so "
                    + "overnight locks aren't cut short — pick Never for open-ended "
                    + "sessions. Touch ID still unlocks in seconds under normal use.")
            }

            Section {
                if let updater, UpdaterController.updatesSupported {
                    UpdatesRows(updater: updater)
                } else {
                    LabeledContent("Version", value: Self.versionString)
                    Text("Automatic updates are available in released builds only.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Updates")
            }
        }
        .formStyle(.grouped)
        // Fill the tab host from the top. A fixed height taller than
        // SettingsWindow.Tab.general.size used to center the Form in the
        // hosting view and clip Startup under the tab bar.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static var versionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// The live rows of the Updates section — separate so the KVO-backed model
/// only exists when the updater actually runs.
private struct UpdatesRows: View {
    @StateObject private var model: UpdaterViewModel

    init(updater: UpdaterController) {
        _model = StateObject(wrappedValue: UpdaterViewModel(updater: updater.updater))
    }

    var body: some View {
        Toggle("Check for updates automatically", isOn: $model.autoChecks)
        LabeledContent("Version", value: GeneralPane.versionString)
        LabeledContent(model.lastCheckedLabel) {
            Button("Check Now") { model.checkNow() }
                .disabled(!model.canCheck)
        }
    }
}

/// Bridges SPUUpdater's KVO properties into SwiftUI.
private final class UpdaterViewModel: ObservableObject {
    private let updater: SPUUpdater
    private var observers: [NSKeyValueObservation] = []

    @Published private(set) var canCheck: Bool
    @Published var autoChecks: Bool {
        didSet {
            if updater.automaticallyChecksForUpdates != autoChecks {
                updater.automaticallyChecksForUpdates = autoChecks
            }
        }
    }

    init(updater: SPUUpdater) {
        self.updater = updater
        canCheck = updater.canCheckForUpdates
        autoChecks = updater.automaticallyChecksForUpdates
        observers.append(updater.observe(\.canCheckForUpdates) { [weak self] updater, _ in
            DispatchQueue.main.async { self?.canCheck = updater.canCheckForUpdates }
        })
        observers.append(updater.observe(\.automaticallyChecksForUpdates) { [weak self] updater, _ in
            DispatchQueue.main.async { self?.autoChecks = updater.automaticallyChecksForUpdates }
        })
    }

    var lastCheckedLabel: String {
        guard let date = updater.lastUpdateCheckDate else { return "Never checked" }
        return "Last checked \(date.formatted(.relative(presentation: .named)))"
    }

    func checkNow() {
        updater.checkForUpdates()
    }
}

// MARK: - Lock Screen

struct LockScreenPane: View {
    @AppStorage(AppSettings.Keys.showClock) private var showClock = true
    @AppStorage(AppSettings.Keys.showDate) private var showDate = true
    @AppStorage(AppSettings.Keys.showHint) private var showHint = true
    @AppStorage(AppSettings.Keys.lockMessage) private var lockMessage = ""
    @AppStorage(AppSettings.Keys.shieldMotionStyle) private var motionStyle = ShieldMotionStyle.wander.rawValue
    @AppStorage(AppSettings.Keys.shieldDimMinutes) private var dimMinutes = 5

    private static let motionChoices: [(style: ShieldMotionStyle, label: String)] = [
        (.wander, "Wander"),
        (.drift, "Gentle drift"),
        (.off, "Off")
    ]

    private static let dimChoices: [(minutes: Int, label: String)] = [
        (2, "2 minutes"),
        (5, "5 minutes"),
        (10, "10 minutes"),
        (15, "15 minutes"),
        (30, "30 minutes"),
        (0, "Never")
    ]

    var body: some View {
        Form {
            Section {
                LockScreenPreview(
                    showClock: showClock,
                    showDate: showDate,
                    showHint: showHint,
                    message: lockMessage,
                    motion: ShieldMotionStyle(rawValue: motionStyle) ?? .wander,
                    dimEnabled: dimMinutes > 0
                )
                .listRowInsets(EdgeInsets())
            }

            Section("Appearance") {
                Toggle("Show clock", isOn: $showClock)
                Toggle("Show date", isOn: $showDate)
                Toggle("Show unlock hint", isOn: $showHint)
            }

            Section {
                TextField("Message", text: $lockMessage, prompt: Text("None"), axis: .vertical)
                    .lineLimit(1...3)
                    .labelsHidden()
            } header: {
                Text("Message")
            } footer: {
                SettingsFooter("Shown to anyone who walks up to the locked screen — "
                    + "\u{201C}Back in 10, render in progress\u{201D} and the like.")
            }

            Section {
                Picker("Motion", selection: $motionStyle) {
                    ForEach(Self.motionChoices, id: \.style.rawValue) { choice in
                        Text(choice.label).tag(choice.style.rawValue)
                    }
                }
                Picker("Dim after", selection: $dimMinutes) {
                    ForEach(Self.dimChoices, id: \.minutes) { choice in
                        Text(choice.label).tag(choice.minutes)
                    }
                }
            } header: {
                Text("Screen Protection")
            } footer: {
                SettingsFooter("Keeps long locks kind to OLED displays. Wander jumps the clock "
                    + "to a new spot every couple of minutes; Gentle drift glides it "
                    + "smoothly across the whole screen from the moment you lock; "
                    + "dimming fades it once you've stepped away. On lock, a brief "
                    + "note confirms what's on. Changes apply from the next lock.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A miniature, live rendition of the shield so toggles can be judged without
/// actually locking the machine.
///
/// The burn-in protection is demoed sped-up: the real drift moves under a
/// point a minute and dimming waits minutes of idle — invisible in a preview —
/// so here drift sweeps its wander box in seconds, Wander relocates every few
/// seconds with the real fade-teleport-fade choreography, and the dim cycle
/// dims and recovers every few seconds. A caption marks the acceleration.
private struct LockScreenPreview: View {
    let showClock: Bool
    let showDate: Bool
    let showHint: Bool
    let message: String
    let motion: ShieldMotionStyle
    let dimEnabled: Bool

    private var hasContent: Bool { showClock || showDate || showHint || !message.isEmpty }
    private var demoActive: Bool { hasContent && (motion != .off || dimEnabled) }

    var body: some View {
        // Frame-cadence timeline so the sped-up sine drift is a true glide,
        // not a 0.5 s hop softened by an ease-in-out. Wander/dim still look
        // right at display rate — their state is piecewise-constant.
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { context in
            let demo = Self.demo(
                at: context.date.timeIntervalSinceReferenceDate,
                motion: motion,
                dimEnabled: dimEnabled
            )
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 3) {
                    if showClock {
                        Text(Self.time.string(from: context.date))
                            .font(.system(size: 36, weight: .thin))
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    if showDate {
                        Text(Self.date.string(from: context.date))
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    if !message.isEmpty {
                        Text(message)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.top, 8)
                    }
                    if showHint {
                        Text("Press any key or click to unlock")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .opacity(demo.hintOpacity)
                            .animation(.easeInOut(duration: 0.55), value: demo.hintOpacity)
                            .padding(.top, 8)
                    }
                    if !hasContent {
                        Text("Just black. Very Medusa.")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .opacity(demo.stackOpacity)
                .animation(.easeInOut(duration: 0.55), value: demo.stackOpacity)
                // Drift: no implicit animation — position is already continuous
                // at 60 Hz. Wander: nil too (teleport happens while alpha is 0).
                .offset(demo.offset)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: 150)

                if demoActive {
                    Text("Sped-up demo")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.25))
                        .padding(6)
                }
            }
            .background(.black)
            .clipped()
        }
    }

    /// The accelerated demo state for one timeline tick. Pure function of the
    /// wall clock so it needs no state and every tick is deterministic.
    private static func demo(at t: TimeInterval, motion: ShieldMotionStyle, dimEnabled: Bool) -> DemoState {
        var demo = DemoState()

        // Dim cycle: 12 s period — bright for 6 s, dimmed (stack ×0.5, hint
        // hidden) for 5.5 s, then the fast recovery.
        if dimEnabled {
            let phase = t.truncatingRemainder(dividingBy: 12)
            if phase >= 6 && phase < 11.5 {
                demo.stackOpacity = 0.5
                demo.hintOpacity = 0
            }
        }

        switch motion {
        case .drift:
            // Same continuous sine the shield uses, compressed into a few
            // seconds so the full-box glide is obvious in the 150 pt preview.
            demo.offset = CGSize(
                width: glide(t, amplitude: 44, period: 9) - 22,
                height: glide(t, amplitude: 28, period: 13) - 14
            )
        case .wander:
            // Relocate every 4 s: fade out for the last half-second of a slot,
            // snap to the next slot's position while invisible, fade back in.
            let slot = Int((t / 4).rounded(.down))
            let phase = t - Double(slot) * 4
            if phase >= 3.4 { demo.stackOpacity = 0 }
            demo.offset = CGSize(
                width: (pseudoRandom(slot * 2 + 1) * 2 - 1) * 70,
                height: (pseudoRandom(slot * 2) * 2 - 1) * 26
            )
        case .off:
            break
        }
        return demo
    }

    private struct DemoState: Equatable {
        var offset: CGSize = .zero
        var stackOpacity: Double = 1
        var hintOpacity: Double = 1
    }

    /// Same continuous sine the shield uses, in preview time. Velocity eases
    /// at the peaks — the old triangle's instant reverse read as stutter.
    private static func glide(_ t: Double, amplitude: Double, period: Double) -> Double {
        guard period > 0 else { return 0 }
        let angle = (t / period) * 2.0 * Double.pi
        return amplitude * (sin(angle) + 1) * 0.5
    }

    /// Deterministic hash-noise in 0..<1 so wander positions are stable per slot.
    private static func pseudoRandom(_ seed: Int) -> Double {
        let x = sin(Double(seed) * 12.9898) * 43758.5453
        return x - x.rounded(.down)
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm"
        return formatter
    }()

    private static let date: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMMM d"
        return formatter
    }()
}

// MARK: - Keep Awake

struct KeepAwakePane: View {
    @AppStorage(AppSettings.Keys.keepAwake) private var keepAwakeWhileLocked = true
    @AppStorage(AppSettings.Keys.keepAwakePresets) private var presetsRaw = "15,30,60,120,240,480,720"
    @AppStorage(AppSettings.Keys.keepAwakeDefaultMinutes) private var defaultMinutes = AppSettings.keepAwakeIndefiniteMinutes
    @AppStorage(AppSettings.Keys.keepAwakeDefaultLevel) private var defaultLevel = AwakeLevel.display.rawValue
    @AppStorage(AppSettings.Keys.keepAwakeGuardEnabled) private var guardEnabled = true
    @AppStorage(AppSettings.Keys.keepAwakeGuardThreshold) private var guardThreshold = 10
    @AppStorage(AppSettings.Keys.keepAwakeEndedNotify) private var endedNotify = true
    @AppStorage(AppSettings.Keys.keepAwakeSoonNotify) private var soonNotify = false
    @AppStorage(AppSettings.Keys.keepAwakeSoonMinutes) private var soonMinutes = 5
    @AppStorage(AppSettings.Keys.keepAwakeShowCountdown) private var showCountdown = false
    @AppStorage(AppSettings.Keys.keepAwakeStartAtLaunch) private var startAtLaunch = false

    private static let durationChoices: [(minutes: Int, label: String)] = [
        (-1, "Indefinitely"),
        (15, "15 minutes"),
        (30, "30 minutes"),
        (60, "1 hour"),
        (120, "2 hours"),
        (240, "4 hours"),
        (480, "8 hours"),
        (720, "12 hours")
    ]

    private static let levelChoices: [(level: AwakeLevel, label: String)] = [
        (.display, "Display awake (screen stays on)"),
        (.system, "System awake (screen may sleep)")
    ]

    private static let thresholdChoices = [5, 10, 15, 20]
    private static let soonChoices = [1, 2, 5, 10, 15]

    var body: some View {
        Form {
            Section {
                Toggle("Keep Mac awake while locked", isOn: $keepAwakeWhileLocked)
            } footer: {
                SettingsFooter("The Lock's own Hold on the shared engine — so long builds, renders, "
                    + "and agents keep running under the shield. Turn off to let the display "
                    + "sleep on its normal schedule.")
            }

            Section {
                TextField("Presets (minutes)", text: $presetsRaw, prompt: Text("15,30,60,120,240,480,720"))
                Picker("Default duration", selection: $defaultMinutes) {
                    ForEach(Self.durationChoices, id: \.minutes) { choice in
                        Text(choice.label).tag(choice.minutes)
                    }
                }
                Picker("Default level", selection: $defaultLevel) {
                    ForEach(Self.levelChoices, id: \.level.rawValue) { choice in
                        Text(choice.label).tag(choice.level.rawValue)
                    }
                }
                Toggle("Start Keep Awake when Medusa starts", isOn: $startAtLaunch)
            } header: {
                Text("Sessions")
            } footer: {
                SettingsFooter("Presets are a comma-separated minute list. The default duration drives "
                    + "Quick start (right-click the menu icon), the hotkey, and start-at-launch. "
                    + "Indefinitely is the default.")
            }

            Section {
                Toggle("End Sessions when the battery runs low", isOn: $guardEnabled)
                Picker("Below", selection: $guardThreshold) {
                    ForEach(Self.thresholdChoices, id: \.self) { threshold in
                        Text("\(threshold)%").tag(threshold)
                    }
                }
                .disabled(!guardEnabled)
            } header: {
                Text("Battery Guard")
            } footer: {
                SettingsFooter("On battery, Sessions end at the threshold or when macOS reports its Final "
                    + "warning — whichever lands first. A dead laptop is worse than a sleeping one. "
                    + "Schedules wait at the same threshold and come back when power returns. "
                    + "Never fires on AC. Does not cover the Lock hold.")
            }

            Section {
                Toggle("Notify when a Session ends", isOn: $endedNotify)
                Toggle("Nudge before a Session ends", isOn: $soonNotify)
                Picker("Nudge lead time", selection: $soonMinutes) {
                    ForEach(Self.soonChoices, id: \.self) { minutes in
                        Text("\(minutes) min").tag(minutes)
                    }
                }
                .disabled(!soonNotify)
            } header: {
                Text("Notifications")
            } footer: {
                SettingsFooter("Ended notifications fire only for Sessions you didn't stop by hand. "
                    + "The nudge carries an Extend action; the menu always offers Extend too. "
                    + "Permission is asked at the first Session start, never before.")
            }

            Section {
                LabeledContent("Toggle a Session") { ShortcutRecorder(keys: .keepAwake) }
                Toggle("Show countdown in the menu bar", isOn: $showCountdown)
            } header: {
                Text("Menu Bar & Shortcut")
            } footer: {
                SettingsFooter("The shortcut ships unassigned and is ignored while locked. The countdown "
                    + "shows the time left in a Session that has an end, beside the icon.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Permissions

struct PermissionsPane: View {
    @StateObject private var status = PermissionsStatus()

    private var accessibility: Bool { status.grants.accessibility }
    private var inputMonitoring: Bool { status.grants.inputMonitoring }
    private var allGranted: Bool { status.grants.all }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(allGranted ? "Medusa is ready" : "Medusa needs two permissions")
                            .font(.headline)
                        Text(allGranted
                            ? "Press \(AppSettings.hotKeyDisplay) anytime to freeze keyboard and mouse."
                            : "Medusa freezes all input until you unlock with Touch ID or your "
                            + "password. macOS requires your explicit consent before any app can do this.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Lets Medusa block keyboard and mouse events.",
                    granted: accessibility
                ) {
                    Permissions.promptAccessibility()
                    Permissions.openAccessibilitySettings()
                }
                PermissionRow(
                    title: "Input Monitoring",
                    detail: "Lets Medusa observe the input stream it blocks.",
                    granted: inputMonitoring
                ) {
                    Permissions.promptInputMonitoring()
                    Permissions.openInputMonitoringSettings()
                }
            } footer: {
                if !allGranted {
                    SettingsFooter("If Medusa is already listed in System Settings, flip its toggle on. "
                        + "This pane updates by itself the moment both are granted.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { status.start() }
        .onDisappear { status.stop() }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 22))
                .foregroundStyle(granted ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Granted")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Button("Open Settings…", action: open)
            }
        }
        .padding(.vertical, 3)
    }
}
