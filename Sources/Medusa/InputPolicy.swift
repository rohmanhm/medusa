import Foundation

/// Pure decision surface for one input event the tap sees while locked.
///
/// Two lock flavors share it:
/// - **Classic** — keyboard and scroll are swallowed no matter who sent them;
///   the mouse always passes and the opaque shield absorbs the click.
/// - **Agent mode** — input an *app* posts (an AI agent typing, clicking,
///   scrolling) passes untouched so the work behind the lock keeps going, while
///   input from the real keyboard and mouse is swallowed. The shield is
///   see-through and click-through in this mode, so the tap is the only thing
///   standing between a real click and the apps below — it must swallow those
///   too. The one exception is the never-trap rule: while the Touch ID /
///   password dialog is up, the real mouse has to reach it.
///
/// "Posted by an app" is read off the event itself: hardware input carries no
/// source process (`eventSourceUnixProcessID == 0`), posted input carries the
/// poster's pid. Medusa is an input shield, not a security boundary — agent
/// mode trusts every app on the Mac exactly as an unlocked session does.
enum InputPolicy {
    enum Kind: Equatable {
        case keyDown
        /// keyUp / flagsChanged.
        case keyOther
        case scroll
        case mouseDown
        /// Mouse button up.
        case mouseOther
    }

    struct Decision: Equatable {
        /// Drop the event before any app sees it.
        let swallow: Bool
        /// Ask the controller to present the unlock dialog.
        let cuesUnlock: Bool
    }

    static func decision(
        kind: Kind,
        postedByApp: Bool,
        agentMode: Bool,
        authenticating: Bool
    ) -> Decision {
        // An agent's own input is never an unlock request, and never blocked.
        if agentMode && postedByApp {
            return Decision(swallow: false, cuesUnlock: false)
        }

        switch kind {
        case .keyDown:
            return Decision(swallow: true, cuesUnlock: true)
        case .keyOther, .scroll:
            return Decision(swallow: true, cuesUnlock: false)
        case .mouseDown:
            return Decision(swallow: agentMode && !authenticating, cuesUnlock: true)
        case .mouseOther:
            return Decision(swallow: agentMode && !authenticating, cuesUnlock: false)
        }
    }
}
