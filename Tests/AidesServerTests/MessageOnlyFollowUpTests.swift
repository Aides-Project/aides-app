import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MessageOnlyFollowUpTests {
    @Test(arguments: [false, true])
    func pairedModesOnBootstrapAndDelta(_ cloud: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        if cloud {
            let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
            let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                     hasCredential: true, connectionID: connection.id)
            try await service.store.update { state in
                state.app.cloudConnections = [connection]
                state.app.models = [model]
                state.revise()
            }
        }
        let start = try await service.bootstrap(deviceID: f.peer)
        let model = try #require(start.state.models.first)
        let route = try #require(ChatModelRoute(model, in: start.state))
        var selection = TurnSelection(revision: await service.store.snapshot().contextRevision ?? 0)
        selection.modelID = model.id
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = start.state.settings.preferenceRevision
        selection.messageOnly = true
        let request = NewMessage(text: "Draft a welcome.", modelID: model.id, approveCloud: cloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.owner)
        let parent = try #require(try await service.store.claimQueuedReply())
        let full = try await service.bootstrap(deviceID: f.peer)
        let page = try await service.changes(after: start.cursor, deviceID: f.peer, timeout: .zero)
        let patches = page.commits.flatMap(\.patches).compactMap(\.task)
        #expect(patches.map(\.status) == [.queued, .running])
        for task in full.state.tasks + patches {
            let fields = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(task)) as? [String: Any])
            #expect((fields["followUpModes"] as? [String]) == (cloud ? [] : ["queue"]))
            #expect(fields["messageOnly"] == nil && fields["selection"] == nil)
        }
        for mode in [ChatFollowUpMode.steer, .queue] {
            let input = ChatFollowUpRequest(workspaceID: start.cursor.workspaceID, chatID: f.chat.id,
                taskID: parent.run.id, originMessageID: parent.origin, attemptID: parent.owner.attemptID,
                requestID: UUID(), mode: mode, text: "Look up the previous notes.", expectedRoute: route,
                approveCloud: cloud, cloudPreferenceRevision: cloud ? start.state.settings.preferenceRevision : nil)
            if !cloud && mode == .queue {
                _ = try await service.followUp(in: f.chat.id, input: input, deviceID: f.peer)
            } else {
                await #expect(throws: (any Error).self) {
                    try await service.followUp(in: f.chat.id, input: input, deviceID: f.peer)
                }
            }
        }
        #expect(await service.store.snapshot().context.calls.isEmpty)
    }
}
