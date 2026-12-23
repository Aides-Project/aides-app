import Testing
@testable import AidesDesktop

struct ApplePrivacyTests {
    @Test func unbundledProcessesCannotRequestDesktopPrivacyAccess() {
        for profile in ["calendar", "reminders", "contacts", "photos", "pages", "numbers", "keynote",
                        "notes", "weather", "music", "unknown"] {
            #expect(!ApplePrivacy.permits(profile: "apple." + profile))
        }
        #expect(!ApplePrivacy.permits(profile: "apple.maps", operation: "locate"))
        #expect(ApplePrivacy.permits(profile: "apple.maps", operation: "search"))
        #expect(ApplePrivacy.permits(profile: "apple.photos", operation: "pick"))
        #expect(ApplePrivacy.permits(profile: "apple.dictionary"))
    }
}
