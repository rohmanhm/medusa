import CoreGraphics

/// What macOS says about this login session right now.
enum SystemSession {
    /// Whether macOS's own lock screen is up.
    static var isScreenLocked: Bool {
        dictionary["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static var dictionary: [String: Any] {
        CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
    }
}
