import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatModelRouteTests {
    @Test func changingBillingRouteInvalidatesSelectionAndSendEvenIfModelIDIsReused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let owner = try await service.pair(code: service.host.createInvite(), name: "Test device").deviceID
        let plan = CloudConnection(method: .qwenTokenPlan, isEnabled: true, modelCount: 1, credentialRevision: 2)
        let key = CloudConnection(id: plan.id, method: .qwenKey, isEnabled: true, modelCount: 1, credentialRevision: 2)
        let chat = Chat(title: "Test", role: .task)
        let model = ModelProfile(name: "Sample", kind: .qwen, endpoint: "", model: "sample",
                                 hasCredential: true, connectionID: plan.id)
        try await service.store.update { state in
            state.app.chats = [chat]
            state.app.cloudConnections = [plan]
            state.app.models = [model]
        }
        let initial = await service.store.snapshot().app
        let route = try #require(ChatModelRoute(model, in: initial))
        try await service.store.update { $0.app.cloudConnections = [key] }
        await #expect(throws: (any Error).self) {
            _ = try await service.selectChatModel(model.id, in: chat.id, deviceID: owner, expecting: route)
        }
        let input = NewMessage(text: "Synthetic", modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                               toolkitMailAccountID: nil, expectedRoute: route)
        await #expect(throws: (any Error).self) {
            _ = try await service.message(in: chat.id, input: input, deviceID: owner)
        }
        let latest = await service.store.snapshot()
        #expect(latest.app.chats.first?.modelID == nil)
        #expect(latest.app.chats.first?.messages.isEmpty == true)
        #expect(latest.runs.isEmpty)
        let updated = try #require(ChatModelRoute(model, in: latest.app))
        let selected = try await service.selectChatModel(model.id, in: chat.id, deviceID: owner, expecting: updated)
        #expect(selected.chats.first?.modelID == model.id)
        await #expect(throws: (any Error).self) {
            _ = try await service.selectChatModel(model.id, in: chat.id, deviceID: owner, expecting: updated, previous: nil)
        }
        // Clients released before the route confirmation field continue to work.
        let legacy = try await service.selectChatModel(model.id, in: chat.id, deviceID: owner)
        #expect(legacy.chats.first?.modelID == model.id)
    }
}
