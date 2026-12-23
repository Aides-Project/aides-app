import AidesCore
import Testing
@testable import AidesDesktop

struct MusicKitLibraryTests {
    @Test func subscriptionAndCloudAreIndependentRequirements() throws {
        for (subscribed, cloud) in [(false, true), (true, false), (false, false)] {
            #expect(throws: AppleFailure.unavailable) {
                try LibraryMusicAccess(developer: "example", user: "test", subscribed: subscribed, cloud: cloud)
            }
        }
        #expect(throws: AppleFailure.unauthorized) {
            try LibraryMusicAccess(developer: "example", user: "", subscribed: true, cloud: true)
        }
        _ = try LibraryMusicAccess(developer: "example", user: "test", subscribed: true, cloud: true)
    }

    @Test @MainActor func unsignedTestHostCannotRequestMusicAccess() async {
        // No entitlement, account, TCC or network operations in this test.
        #expect(!ApplePrivacy.permits(profile: "apple.music"))
        #expect(SystemMusicLibrary().access == .unavailable)
    }
}
