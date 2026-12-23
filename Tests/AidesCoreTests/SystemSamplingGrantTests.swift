import Foundation
import Testing
import AidesCore

struct SystemSamplingGrantTests {
    @Test func legacyAndFileOnlyProfilesNeverAuthorizeMonitoring() throws {
        var profile = DeviceProfile(UUID(), alias:"", enabled:true)
        let old = try JSONDecoder().decode(DeviceProfile.self, from:JSONEncoder().encode(profile))
        #expect(!old.systemAvailable)
        #expect(old.available)
        profile.systemGrant = UUID()
        profile.enabled = false
        let current = try JSONDecoder().decode(DeviceProfile.self, from:JSONEncoder().encode(profile))
        #expect(current.systemAvailable)
        #expect(!current.available)
        #expect(current.systemGrant == profile.systemGrant)
        profile.lastSeen = .now.addingTimeInterval(-31)
        #expect(!profile.systemAvailable)
        profile.lastSeen = .now
        profile.systemGrant = nil
        #expect(!profile.systemAvailable)
    }
}

extension SystemSamplingGrantTests {
    @Test func scopeIsClosedAndPreservesDestinationConsent() {
        for cloud in [false, true] {
            let selection = SystemSelection(device:UUID(), grant:UUID(), cloud:cloud)
            #expect(SystemSelection(selection.selector) == selection)
            #expect(SystemSelection(selection.selector + ":other") == nil)
            #expect(SystemSelection(selection.selector.replacingOccurrences(of:"startup", with:"custom")) == nil)
            #expect(SystemSelection(selection.selector + "\n") == nil)
        }
    }
}
