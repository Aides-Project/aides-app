import CryptoKit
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
            return desktop.weatherExpires.map { $0 > Date() } ?? false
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
        var weatherExpires: Date?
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
            for (key, value) in entitlements where AppleServiceSigning.enabled(value) {
                identity.granted.insert(key)
            }
            for (key, value) in info where key.hasSuffix("UsageDescription") {
                if let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    identity.descriptions.insert(key)
                }
            }

            // MusicKit is an App Service, not a code-signing entitlement.
            // The explicit build flag records configuration, not service availability.
            guard let team = signed[kSecCodeInfoTeamIdentifier] as? String,
                  let requirement = AppleServiceSigning.requirement(info: info, team: team),
                  SecCodeCheckValidity(running, [], requirement) == errSecSuccess,
                  let flags = signed[kSecCodeInfoFlags] as? UInt32,
                  flags & SecCodeSignatureFlags.runtime.rawValue != 0,
                  flags & SecCodeSignatureFlags.adhoc.rawValue == 0
            else { return identity }
            identity.music = AppleServiceSigning.enabled(info["AidesMusicKitEnabled"]) &&
                identity.descriptions.contains("NSAppleMusicUsageDescription")
            if identity.granted.contains("com.apple.developer.weatherkit"),
               entitlements["com.apple.developer.team-identifier"] as? String == team,
               entitlements["com.apple.application-identifier"] as? String == team + "." + expectedID {
                identity.weatherExpires = AppleServiceSigning.weatherExpiry(
                    info: info, profile: bundle.bundleURL.appending(path: "Contents/embedded.provisionprofile")
                )
            }
            return identity
        }
    }
}

/// Check the signed review against the actual process. macOS separately enforces
/// provisioning and each adapter checks live service access on the selected Mac.
enum AppleServiceSigning {
    static func enabled(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
    }

    static func requirement(info: [String: Any], team: String) -> SecRequirement? {
        guard team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              info["AidesAppleServiceTeam"] as? String == team else { return nil }
        let issuer: Int, leaf: Int
        switch info["AidesAppleServiceSigning"] as? String {
        case "development":
            guard info["SUFeedURL"] == nil, info["SUPublicEDKey"] == nil else { return nil }
            (issuer, leaf) = (1, 12)
        case "developerID":
            (issuer, leaf) = (6, 13)
        default:
            return nil
        }
        let rule = """
        anchor apple generic and certificate leaf[subject.OU] = "\(team)"
        and certificate 1[field.1.2.840.113635.100.6.2.\(issuer)] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.\(leaf)] exists
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func weatherExpiry(info: [String: Any], profile: URL) -> Date? {
        guard enabled(info["AidesWeatherKitEnabled"]),
              let expires = info["AidesWeatherKitProfileExpires"] as? Date, expires > Date(),
              let expected = info["AidesWeatherKitProfileSHA256"] as? String,
              let attributes = try? profile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let data = try? Data(contentsOf: profile),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected
        else { return nil }
        return expires
    }
}
