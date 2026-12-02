import Foundation

/// Bounded exponential backoff for reconnecting to a local app-server.
/// Kept pure so the policy is easy to test and reason about.
enum ReconnectPolicy {
    static let baseDelay: TimeInterval = 5
    static let maximumDelay: TimeInterval = 60

    /// `attempt` is 1-based: 5s, 10s, 20s, 40s, 60s, 60s, ...
    static func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return baseDelay }
        let exponent = min(attempt - 1, 4)
        let delay = baseDelay * pow(2, Double(exponent))
        return min(delay, maximumDelay)
    }
}

/// Thread identifiers come from Codex's local database. They are ULIDs/UUIDs;
/// rejecting anything else also prevents a malformed value from changing the
/// codex:// deep link or being interpolated into automation scripts.
enum ThreadID {
    static func isValid(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 45, 95, 48...57, 65...90, 97...122: // - _ 0-9 A-Z a-z
                return true
            default:
                return false
            }
        }
    }
}
