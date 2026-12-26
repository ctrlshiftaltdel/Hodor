import Foundation
import HodorCore
import IOKit

/// Conservative external display detector safe for headless root LaunchDaemons (no WindowServer required).
/// Only returns `.noExternal` when topology enumeration succeeds cleanly, an embedded panel is positively
/// identified, and zero external displays are found. Returns `.unknown` on any uncertainty (P1-05, P1-06).
public enum DisplayProbe {
    public static func detect() -> DisplayPresence {
        if let dcpResult = detectViaAppleSiliconDCP() {
            return dcpResult
        }
        // Without a positively validated topology, return `.unknown` rather than guessing `.noExternal`
        // from `AppleClamshellCausesSleep` alone (P1-06).
        return .unknown
    }

    public static func readClamshellCausesSleep() -> Bool? {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(rootDomain) }

        guard let prop = IORegistryEntryCreateCFProperty(
            rootDomain,
            "AppleClamshellCausesSleep" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return prop as? Bool
    }

    /// Inspects `DCPAVServiceProxy` entries on Apple Silicon.
    /// Fixed immutable handle release per iteration (P1-05) and iterator validity check (P1-06).
    private static func detectViaAppleSiliconDCP() -> DisplayPresence? {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("DCPAVServiceProxy"),
            &iterator
        )
        guard kr == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var sawEmbedded = false
        var sawExternal = false
        var sawAmbiguous = false

        while true {
            let service = IOIteratorNext(iterator)
            guard service != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(service) }

            let location = IORegistryEntryCreateCFProperty(
                service,
                "Location" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String

            let connected = (IORegistryEntryCreateCFProperty(
                service,
                "ExternalDisplay" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? Bool) ?? false

            if let loc = location {
                if loc.caseInsensitiveCompare("External") == .orderedSame {
                    sawExternal = true
                } else if loc.caseInsensitiveCompare("Embedded") == .orderedSame {
                    sawEmbedded = true
                } else {
                    sawAmbiguous = true
                }
            } else {
                sawAmbiguous = true
            }

            if connected {
                sawExternal = true
            }
        }

        // If the registry changed mid-iteration, do not trust a negative result (P1-06).
        guard IOIteratorIsValid(iterator) != 0 else {
            return .unknown
        }
        if sawExternal { return .hasExternal }
        if sawEmbedded && !sawAmbiguous { return .noExternal }
        return .unknown
    }
}
