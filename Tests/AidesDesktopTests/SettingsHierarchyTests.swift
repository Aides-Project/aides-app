import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct SettingsHierarchyTests {
    @Test func discardingNamesTheEditorAndActualHistoryDestinationWithoutSecrets() throws {
        var state = AppState()
        let connection = CloudConnection(method: .openAIKey, account: "private@example.test", credentialRevision: 3)
        state.cloudConnections = [connection]
        var history = SettingsHistory(entry: .usage)
        let step = SettingsHistory.ModelStep.replace(connection.id, revision: 3)
        #expect(history.leave(.model(step), available: { _ in true }) == true)
        history.dirty = true
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, available: { _ in true }) == false)
        let description = history.discardMessage(in: state)
        #expect(description.contains(L10n.text("Replace key")))
        #expect(description.contains(SettingsPane.usage.title))
        #expect(!description.contains(connection.id.uuidString))
        #expect(!description.contains("private@example.test"))
        history.pending = nil
        #expect(history.dirty && history.visit.model == step)
        #expect(history.leave(.close, available: { _ in true }) == false)
        let close = history.discardMessage(in: state)
        #expect(close.contains(L10n.text("Replace key")))
        #expect(!close.contains(SettingsPane.usage.title))
        #expect(history.leave(.close, discarding: true, available: { _ in true }) == true)
    }
}
