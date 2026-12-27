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
        let enabled = state.enableCloudConnection(id)
        #expect(enabled)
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

    @Test func selectOnlyDownloadedRunnableMLXProfiles() {
        let item = LocalModelLibraryPreview.installation
        let ready = ModelProfile(name: "Ready", kind: .mlx, endpoint: "", model: item.id, downloadAvailable: true)
        let missing = ModelProfile(name: "Missing", kind: .mlx, endpoint: "", model: item.id, downloadAvailable: false)
        let cloud = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: item.id)
        #expect(item.chatProfile(in: [missing, cloud]) == nil)
        #expect(item.chatProfile(in: [missing, cloud, ready])?.id == ready.id)
        for status in [LocalModelInstallStatus.failed, .cancelled, .downloading] {
            let pending = LocalModelInstallation(variant: item.variant, modelName: item.modelName,
                                                 status: status, downloadedBytes: 0, error: nil)
            #expect(pending.chatProfile(in: [ready]) == nil)
        }
    }

    @Test func splitGeneratedMLXVersionWithoutChangingUserText() {
        let raw = "Sample · Name · 4-bit"
        let id = "sample-4bit"
        let local = ModelProfile(name: raw, kind: .mlx, endpoint: "", model: id, downloadAvailable: true)
        let remote = ModelProfile(name: raw, kind: .openAI, endpoint: "", model: id)
        #expect(local.localPickerName == "Sample · Name (4-bit)")
        #expect(remote.localPickerName == raw)
        #expect(LocalModelDisplay.name(raw, variantID: "sample-8bit") == raw)
        let choices = LocalModelChoices.review.options(for: local.id, in: [local])
        #expect(choices.last?.title == local.localPickerName)
    }

    @Test func translationDisambiguatesVisibleModelNamesWithoutChangingRouting() {
        let raw = "Sample · 4-bit"
        let local = ModelProfile(name: raw, kind: .mlx, endpoint: "", model: "sample-4bit")
        let alias = ModelProfile(name: "Sample (4-bit)", kind: .mlx, endpoint: "", model: "another")
        let cloud = ModelProfile(name: alias.name, kind: .openAI, endpoint: "", model: "cloud")
        let title = "Sample (4-bit) (Local)"
        let unique = ComponentTranslationForm.modelLabel(local, kind: "Local", among: [local, cloud])
        #expect(unique == title)
        let choices = [local, alias, cloud]
        let first = ComponentTranslationForm.modelLabel(local, kind: "Local", among: choices)
        let second = ComponentTranslationForm.modelLabel(alias, kind: "Local", among: choices)
        #expect(first != second)
        #expect(first.hasPrefix(title) && first.contains(local.id.uuidString.prefix(8)))
        #expect(second.hasPrefix(title) && second.contains(alias.id.uuidString.prefix(8)))
        #expect(local.name == raw && local.model == "sample-4bit")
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
