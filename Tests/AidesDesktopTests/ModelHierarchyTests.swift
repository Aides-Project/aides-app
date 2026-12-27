import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ModelHierarchyTests {
    @Test func savedAndEnabledConnectionsUseChatEligibility() {
        var state = AppState()
        let id = CloudPreviewData.save(.openAIKey, to: &state)
        guard var connection = state.cloudConnections?.first else {
            Issue.record("Missing fixture connection")
            return
        }
        #expect(CloudModelAvailability(connection, in: state) == .saved)
        #expect(state.enableCloudConnection(id))
        connection.isEnabled = true
        connection.modelCount = 99
        #expect(CloudModelAvailability(connection, in: state) == .ready(2))
        state.models[0].hasCredential = false
        #expect(CloudModelAvailability(connection, in: state) == .ready(1))
        state.models[1].hasCredential = false
        #expect(CloudModelAvailability(connection, in: state) == .unavailable)
    }

    @Test func confirmationChecksBothSidesOfBillingSwitch() {
        let next = CloudConnection(method: .chatGPTSubscription)
        var old = CloudConnection(method: .openAIKey, isEnabled: true)
        let other = CloudConnection(method: .xAIKey, isEnabled: true)
        let confirm = CloudEnableReview(next, in: [other, next, old])
        #expect(confirm.previous == old)
        #expect(confirm.isCurrent(in: [old, next]))
        #expect(!confirm.isCurrent(in: [next]))
        #expect(!confirm.isCurrent(in: [old]))
        old.credentialRevision = 1
        #expect(!confirm.isCurrent(in: [old, next]))
        #expect(CloudEnableReview(next, in: [next, other]).previous == nil)
    }

    #if DEBUG
    @Test func switchingShowsBothMethodsAndScopeWithoutCredentials() throws {
        let name = "model-hierarchy-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let locale = DesktopLocalization(preferences: store)
        let old = CloudConnection(method: .chatGPTSubscription, isEnabled: true, account: "fixture@example.invalid")
        let next = CloudConnection(method: .openAIKey)
        DesktopLocalization.$shared.withValue(locale) {
            for (language, scope) in [(AppLanguage.english, "all workspace devices"), (.simplifiedChinese, "所有设备")] {
                locale.language = language
                let text = CloudEnableReview(next, in: [old, next]).message
                #expect(text.contains(scope))
                #expect(text.contains(old.method.displayLabel))
                #expect(text.contains(next.method.displayLabel))
                #expect(!text.contains(old.id.uuidString))
                #expect(!text.contains("fixture"))
            }
        }
    }
    #endif
}
