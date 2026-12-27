import Foundation

public enum HodorVersion {
    public static let marketingVersion = "1.0.6"
    public static let buildNumber = "7"

    /// Compares two (marketingVersion, buildNumber) pairs numerically.
    /// Returns `.orderedAscending` if lhs < rhs, `.orderedDescending` if lhs > rhs, `.orderedSame` if equal.
    public static func compare(
        version lhsVersion: String,
        build lhsBuild: String?,
        toVersion rhsVersion: String,
        build rhsBuild: String?
    ) -> ComparisonResult {
        let lhsParts = numericComponents(of: lhsVersion)
        let rhsParts = numericComponents(of: rhsVersion)
        let maxCount = max(lhsParts.count, rhsParts.count)
        for i in 0..<maxCount {
            let l = i < lhsParts.count ? lhsParts[i] : 0
            let r = i < rhsParts.count ? rhsParts[i] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }

        if let lb = lhsBuild, let rb = rhsBuild {
            let lbParts = numericComponents(of: lb)
            let rbParts = numericComponents(of: rb)
            let maxB = max(lbParts.count, rbParts.count)
            for i in 0..<maxB {
                let l = i < lbParts.count ? lbParts[i] : 0
                let r = i < rbParts.count ? rbParts[i] : 0
                if l < r { return .orderedAscending }
                if l > r { return .orderedDescending }
            }
        }
        return .orderedSame
    }

    private static func numericComponents(of version: String) -> [Int] {
        version
            .split(separator: ".")
            .map { part -> Int in
                let digits = part.prefix(while: { $0.isNumber })
                return Int(digits) ?? 0
            }
    }
}
