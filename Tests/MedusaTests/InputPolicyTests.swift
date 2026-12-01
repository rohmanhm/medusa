import XCTest
@testable import Medusa

/// The per-event rule the tap follows while locked. Hardware input carries no
/// source process; input an app posts (an AI agent typing or clicking) does.
final class InputPolicyTests: XCTestCase {
    private func decide(
        _ kind: InputPolicy.Kind,
        postedByApp: Bool = false,
        agentMode: Bool,
        authenticating: Bool = false
    ) -> InputPolicy.Decision {
        InputPolicy.decision(
            kind: kind,
            postedByApp: postedByApp,
            agentMode: agentMode,
            authenticating: authenticating
        )
    }

    // MARK: Classic lock (agent mode off) — unchanged behavior

    func testClassicLockSwallowsKeysAndScrollNoMatterWhoSentThem() {
        for postedByApp in [false, true] {
            XCTAssertEqual(
                decide(.keyDown, postedByApp: postedByApp, agentMode: false),
                .init(swallow: true, cuesUnlock: true)
            )
            XCTAssertEqual(
                decide(.keyOther, postedByApp: postedByApp, agentMode: false),
                .init(swallow: true, cuesUnlock: false)
            )
            XCTAssertEqual(
                decide(.scroll, postedByApp: postedByApp, agentMode: false),
                .init(swallow: true, cuesUnlock: false)
            )
        }
    }

    func testClassicLockNeverSwallowsTheMouse() {
        for postedByApp in [false, true] {
            for authenticating in [false, true] {
                XCTAssertEqual(
                    decide(.mouseDown, postedByApp: postedByApp, agentMode: false, authenticating: authenticating),
                    .init(swallow: false, cuesUnlock: true)
                )
                XCTAssertEqual(
                    decide(.mouseOther, postedByApp: postedByApp, agentMode: false, authenticating: authenticating),
                    .init(swallow: false, cuesUnlock: false)
                )
            }
        }
    }

    // MARK: Agent mode — apps keep working, the human is still locked out

    func testAgentModeLetsEverythingAnAppPostsThroughWithoutCueingUnlock() {
        for kind in [InputPolicy.Kind.keyDown, .keyOther, .scroll, .mouseDown, .mouseOther] {
            for authenticating in [false, true] {
                XCTAssertEqual(
                    decide(kind, postedByApp: true, agentMode: true, authenticating: authenticating),
                    .init(swallow: false, cuesUnlock: false),
                    "\(kind) authenticating=\(authenticating)"
                )
            }
        }
    }

    func testAgentModeStillSwallowsTheRealKeyboardAndScroll() {
        XCTAssertEqual(decide(.keyDown, agentMode: true), .init(swallow: true, cuesUnlock: true))
        XCTAssertEqual(decide(.keyOther, agentMode: true), .init(swallow: true, cuesUnlock: false))
        XCTAssertEqual(decide(.scroll, agentMode: true), .init(swallow: true, cuesUnlock: false))
    }

    func testAgentModeSwallowsRealClicksBecauseTheShieldNoLongerAbsorbsThem() {
        XCTAssertEqual(decide(.mouseDown, agentMode: true), .init(swallow: true, cuesUnlock: true))
        XCTAssertEqual(decide(.mouseOther, agentMode: true), .init(swallow: true, cuesUnlock: false))
    }

    /// The never-trap rule: once the Touch ID / password dialog is up, the real
    /// mouse must reach it (Cancel, Enter Password, the password field).
    func testAgentModeLetsTheRealMouseReachTheAuthDialog() {
        XCTAssertEqual(
            decide(.mouseDown, agentMode: true, authenticating: true),
            .init(swallow: false, cuesUnlock: true)
        )
        XCTAssertEqual(
            decide(.mouseOther, agentMode: true, authenticating: true),
            .init(swallow: false, cuesUnlock: false)
        )
    }
}
