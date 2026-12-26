import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ModelManagementTests {
    #if DEBUG
    @Test func removalExplainsScopeAndImpactWithoutExposingIdentity() throws {
        let name = "model-notice-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let language = DesktopLocalization(preferences: store)
        let connection = CloudConnection(method: .openAIKey)
        DesktopLocalization.$shared.withValue(language) {
            for (choice, scope, impact) in [(AppLanguage.english, "all workspace devices", "another model"),
                                            (.simplifiedChinese, "工作区的所有设备", "重新选择模型")] {
                language.language = choice
                let text = CloudConnectionNotice.removal(connection)
                #expect(text.contains(scope))
                #expect(text.contains(impact))
                #expect(text.contains(connection.method.displayLabel))
                #expect(!text.contains(connection.id.uuidString))
            }
        }
    }
    #endif
}
