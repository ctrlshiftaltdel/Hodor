import Foundation

/// Shared, bounded duration parser and formatter used by CLI, XPC daemon, and GUI (P2-03).
public enum DurationParser {
    /// Minimum allowed hold timer (1 second).
    public static let minSeconds: Double = 1.0
    /// Maximum allowed hold timer (7 days = 604,800 seconds).
    public static let maxSeconds: Double = 7 * 24 * 3600

    /// Parses strings like `"30m"`, `"1h"`, `"2.5h"`, `"90s"` into bounded finite seconds.
    public static func parse(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.count >= 2 else { return nil }
        let unit = s.last!
        guard let value = Double(s.dropLast()), value.isFinite, value > 0 else { return nil }

        let multiplier: Double
        switch unit {
        case "s": multiplier = 1.0
        case "m": multiplier = 60.0
        case "h": multiplier = 3600.0
        default: return nil
        }

        let seconds = value * multiplier
        return validate(seconds)
    }

    /// Validates an arbitrary numeric duration (e.g. from XPC) against finite bounds.
    /// Returns `0` for `<= 0` (meaning no timer) or `nil` if non-finite / out of range.
    public static func validateOptional(_ seconds: Double) -> Double? {
        guard seconds.isFinite else { return nil }
        if seconds <= 0 { return 0 }
        return validate(seconds)
    }

    public static func validate(_ seconds: Double) -> Double? {
        guard seconds.isFinite, seconds >= minSeconds, seconds <= maxSeconds else {
            return nil
        }
        return seconds
    }

    /// Safely formats a duration without integer overflow traps.
    public static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0s" }
        let clamped = min(seconds, maxSeconds)
        let total = Int(clamped.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }
}
