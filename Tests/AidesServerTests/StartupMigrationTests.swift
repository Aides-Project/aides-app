import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct StartupMigrationTests {
    @Test func onlyUnusedLegacySecretaryIsRemoved() {
        var state = ServerState()
        let unused = Chat(title: "秘书", role: .secretary)
        let ordinary = Chat(title: "Secretary", role: .task)
        var history = Chat(title: "Secretary", role: .secretary)
        let input = Message("Prior message", role: .user)
        history.messages = [input]
        state.app.chats = [unused, ordinary, history]
        state.runs = [Run(chatID: history.id, input: input, modelID: nil)]
        state.app.models = [.init(name: "Test", kind: .mlx, endpoint: "", model: "mock", keepLoaded: true)]
        state.retireMLXResidency()
        #expect(state.app.chats.map(\.role) == [.secretary, .task, .secretary])
        state.app.models[0].keepLoaded = true
        for _ in 0..<2 {
            state.retireSecretary()
            #expect(state.app.models[0].keepLoaded == true)
            #expect(state.app.chats.map(\.id) == [ordinary.id, history.id])
            #expect(state.app.chats.map(\.title) == ["Secretary", "Chat"])
            #expect(state.app.chats.allSatisfy { $0.role == .task })
            #expect(state.app.chats.last?.messages.first?.id == input.id)
            #expect(state.runs.first?.inputMessageID == input.id)
        }
    }

    @Test func mlxOnlyWorkspaceMigratesIndependently() {
        var state = ServerState()
        let model = ModelProfile(name: "Test", kind: .mlx, endpoint: "", model: "mock",
                                 contextLength: 32768, keepLoaded: true)
        state.app.models = [model]
        state.retireSecretary()
        #expect(state.app.models.first?.keepLoaded == true)
        for _ in 0..<2 {
            state.retireMLXResidency()
            #expect(state.app.models.first?.keepLoaded == false)
            #expect(state.app.models.first?.contextLength == 32768)
            #expect(state.app.models.first?.id == model.id && state.app.chats.isEmpty)
        }
    }
}
