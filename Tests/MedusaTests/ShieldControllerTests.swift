import AppKit
import XCTest
@testable import Medusa

final class ShieldControllerTests: XCTestCase {
    private let authLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    private let lockedLevel = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))

    /// Far outside every display, so the overlays under test never show.
    private var layout = [NSRect(x: -30_000, y: -30_000, width: 40, height: 30)]

    override func setUp() {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testOverlaysRebuiltDuringAuthStayBelowTheAuthDialog() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show()
        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        shield.setAuthMode(true)
        XCTAssertEqual(shield.windowLevels, [authLevel])

        layout = [NSRect(x: -30_000, y: -30_000, width: 50, height: 30)]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        spin(ShieldRebuild.coalesceDelay + 0.25)

        XCTAssertEqual(shield.windowLevels, [authLevel])
        shield.hide()
    }

    func testOverlaysAddedForANewDisplayDuringAuthStayBelowTheAuthDialog() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show()
        shield.setAuthMode(true)

        layout.append(NSRect(x: -31_000, y: -30_000, width: 40, height: 30))
        shield.reaffirm()

        XCTAssertEqual(shield.windowLevels, [authLevel, authLevel])
        shield.hide()
    }

    func testEndingAuthRaisesEveryOverlayBackToFullShielding() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show()
        shield.setAuthMode(true)
        shield.setAuthMode(false)

        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        shield.hide()
    }

    func testANewLockStartsAtFullShieldingAfterAnAuthThatNeverEnded() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show()
        shield.setAuthMode(true)
        shield.hide()

        shield.show()

        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        shield.hide()
    }

    // MARK: Agent mode — a see-through shield AI apps can click through

    func testAClassicShieldAbsorbsClicksAndHidesTheScreen() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show()

        XCTAssertEqual(shield.windowsPassClicksThrough, [false])
        XCTAssertEqual(shield.windowsAreSeeThrough, [false])
        XCTAssertEqual(shield.windowsHiddenFromCapture, [false])
        shield.hide()
    }

    func testAnAgentModeShieldIsSeeThroughAndLetsClicksReachTheAppsBelow() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true)

        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertEqual(shield.windowsAreSeeThrough, [true])
        // Screenshots an agent takes should show the apps, not the lock badge.
        XCTAssertEqual(shield.windowsHiddenFromCapture, [true])
        // It must never take keyboard focus away from the app an agent types in.
        XCTAssertEqual(shield.windowsCanBecomeKey, [false])
        shield.hide()
    }

    func testAnAgentModeShieldAbsorbsClicksOnlyWhileTheAuthDialogIsUp() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true)

        shield.setAuthMode(true)
        XCTAssertEqual(shield.windowLevels, [authLevel])
        XCTAssertEqual(shield.windowsPassClicksThrough, [false])

        shield.setAuthMode(false)
        XCTAssertEqual(shield.windowLevels, [lockedLevel])
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        shield.hide()
    }

    func testAnAgentModeShieldRebuiltForADisplayChangeStaysInAgentMode() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true)

        layout.append(NSRect(x: -31_000, y: -30_000, width: 40, height: 30))
        shield.reaffirm()

        XCTAssertEqual(shield.windowsPassClicksThrough, [true, true])
        XCTAssertEqual(shield.windowsAreSeeThrough, [true, true])
        shield.hide()
    }

    func testAnAgentModeShieldCanBlurTheScreenAndStaysClickThroughAndOutOfCapture() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true, blurred: true)

        XCTAssertEqual(shield.windowsAreBlurred, [true])
        // The blur must not cost agents anything: still click-through, still
        // excluded from the screenshots they work from.
        XCTAssertEqual(shield.windowsPassClicksThrough, [true])
        XCTAssertEqual(shield.windowsHiddenFromCapture, [true])
        shield.hide()
    }

    func testAnAgentModeShieldWithoutBlurLeavesTheScreenClear() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true, blurred: false)

        XCTAssertEqual(shield.windowsAreBlurred, [false])
        shield.hide()
    }

    func testAClassicShieldIsNeverBlurredEvenIfAskedTo() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: false, blurred: true)

        XCTAssertEqual(shield.windowsAreBlurred, [false])
        XCTAssertEqual(shield.windowsAreSeeThrough, [false])
        shield.hide()
    }

    func testAClassicLockAfterAnAgentModeLockIsOpaqueAgain() {
        let shield = ShieldController(frames: { [unowned self] in self.layout })
        shield.show(agentMode: true)
        shield.hide()
        shield.show()

        XCTAssertEqual(shield.windowsPassClicksThrough, [false])
        XCTAssertEqual(shield.windowsAreSeeThrough, [false])
        shield.hide()
    }
}
