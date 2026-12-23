import Foundation
import Security

/// These are process prerequisites only. Each adapter must still check live
/// authorization on the selected Mac, including revocation during a request.
enum ApplePrivacy {
    private static let desktop = DesktopIdentity.current()

    static func permits(profile: String, operation: String? = nil) -> Bool {
        switch profile {
        case "apple.calendar":
            return desktop.allows("personal-information.calendars",
                                  "NSCalendarsWriteOnlyAccessUsageDescription", "NSCalendarsFullAccessUsageDescription")
        case "apple.reminders":
            return desktop.allows("personal-information.calendars", "NSRemindersFullAccessUsageDescription")
        case "apple.contacts":
            return desktop.allows("personal-information.addressbook", "NSContactsUsageDescription")
        case "apple.photos":
            return operation == "pick" || desktop.allows("personal-information.photos-library",
                                                        "NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription")
        case "apple.maps":
            return operation != "locate" || desktop.allows("personal-information.location",
                                                           "NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription")
        case "apple.notes", "apple.pages", "apple.numbers", "apple.keynote":
            return desktop.allows("automation.apple-events", "NSAppleEventsUsageDescription")
        case "apple.weather":
            return desktop.weather
        case "apple.music":
            return desktop.music
        case "apple.files", "apple.translation", "apple.dictionary", "apple.shortcuts":
            return true
        default:
            return false
        }
    }

    // Only immutable, signed claims are cached. Never cache a TCC decision.
    private struct DesktopIdentity: Sendable {
        var granted = Set<String>()
        var descriptions = Set<String>()
        var weather = false
        var music = false

        func allows(_ entitlement: String, _ keys: String...) -> Bool {
            granted.contains("com.apple.security." + entitlement) && descriptions.isSuperset(of: keys)
        }

        static func current() -> Self {
            let bundle = Bundle.main
            let expectedID = "org.typogalaxy.aides"
            guard bundle.bundleURL.pathExtension == "app",
                  bundle.bundleIdentifier == expectedID,
                  bundle.executableURL == bundle.bundleURL.appending(path: "Contents/MacOS/AidesDesktop")
            else { return Self() }
            var running: SecCode?, code: SecStaticCode?, result: CFDictionary?
            guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
                  SecCodeCheckValidity(running, [], nil) == errSecSuccess,
                  SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &result) == errSecSuccess,
                  let signed = result as NSDictionary?,
                  signed[kSecCodeInfoIdentifier] as? String == expectedID,
                  let info = signed[kSecCodeInfoPList] as? [String: Any],
                  info["CFBundleIdentifier"] as? String == expectedID,
                  info["CFBundleExecutable"] as? String == "AidesDesktop",
                  let entitlements = signed[kSecCodeInfoEntitlementsDict] as? [String: Any]
            else { return Self() }

            var identity = Self()
            for (key, value) in entitlements where value as? Bool == true {
                identity.granted.insert(key)
            }
            for (key, value) in info where key.hasSuffix("UsageDescription") {
                if let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    identity.descriptions.insert(key)
                }
            }

            // MusicKit is an App Service, not a code-signing entitlement.
            // The explicit build flag records configuration, not service availability.
            guard let team = signed[kSecCodeInfoTeamIdentifier] as? String, !team.isEmpty,
                  let flags = signed[kSecCodeInfoFlags] as? UInt32,
                  flags & SecCodeSignatureFlags.runtime.rawValue != 0,
                  flags & SecCodeSignatureFlags.adhoc.rawValue == 0
            else { return identity }
            identity.music = info["AidesMusicKitEnabled"] as? Bool == true &&
                identity.descriptions.contains("NSAppleMusicUsageDescription")
            identity.weather = identity.granted.contains("com.apple.developer.weatherkit") &&
                entitlements["com.apple.developer.team-identifier"] as? String == team &&
                entitlements["com.apple.application-identifier"] as? String == team + "." + expectedID &&
                FileManager.default.isReadableFile(atPath: bundle.bundleURL.appending(path: "Contents/embedded.provisionprofile").path)
            return identity
        }
    }
}
