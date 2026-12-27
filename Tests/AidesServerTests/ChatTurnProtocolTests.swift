import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ChatTurnProtocolTests {
    @Test func additiveVersionRequiresBothOffersOnEachRequest() async throws {
        let app = try await Application.make(.testing)
        do {
            for (base, turn) in [(["1"], ["1"]), (["1"], []), ([], ["1"]), (["2"], ["1"]),
                                 (["1", "1"], ["1"]), (["1"], ["1", "1"]), (["1"], ["2"]), (["1"], ["1"])] {
                var headers = HTTPHeaders()
                for version in base { headers.add(name: ChatPresentationProtocol.header, value: version) }
                for version in turn { headers.add(name: ChatPresentationProtocol.turnHeader, value: version) }
                let request = Request(application: app, method: .GET, url: "/", headers: headers,
                                      collectedBody: ByteBuffer(), on: app.eventLoopGroup.next())
                let enabled = ChatProjection.available && base == ["1"]
                let expected = enabled && turn == ["1"]
                let response = try await ChatProjection.withRequest(request) {
                    #expect(ChatProjection.enabled == enabled)
                    #expect(ChatProjection.turnEnabled == expected)
                    return Response(status: .ok)
                }
                #expect(response.headers[ChatPresentationProtocol.header] == (enabled ? ["1"] : []))
                #expect(response.headers[ChatPresentationProtocol.turnHeader] == (expected ? ["1"] : []))
                #expect(!ChatProjection.turnEnabled)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}

extension ChatTurnProtocolTests {
    @Test func pairedHistoryAndDeltaUseTheSameCommittedIdentity() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let input = NewMessage(text: "Review changes", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let cursor = try await f.service.bootstrap(deviceID: f.peer).cursor
        let answer = CallResult(id: UUID(), output: .init(text: "Ready", inputTokens: 4, outputTokens: 1))
        try await f.service.store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: answer, trace: .init())
        }
        let service = try await AidesService(host: f.service.host)
        let expected = ChatTurnIdentity(workspaceID: cursor.workspaceID, areaID: f.chat.areaID,
                                        projectID: f.project.id, chatID: f.chat.id,
                                        originMessageID: claim.origin, taskID: claim.run.id,
                                        attemptID: claim.owner.attemptID)
        let event = try #require(try await service.taskProgress(claim.run.id, after: 0, deviceID: f.peer).summary)
        #expect(ChatResultIdentity(event, turn: expected) != nil)
        let snapshot = await service.store.snapshot()
        #expect(snapshot.app.chats.first?.messages.last?.turnIdentity == nil)
        try await ChatProjection.$enabled.withValue(true) {
            for enabled in [true, false, true] {
                try await ChatProjection.$turnEnabled.withValue(enabled) {
                    let identity = enabled && ChatProjection.available ? expected : nil
                    let latest = try await service.bootstrap(deviceID: f.peer)
                    let delta = try await service.changes(after: cursor, deviceID: f.peer, timeout: .zero)
                    let patch = try #require(delta.commits.flatMap(\.patches).compactMap(\.message).first)
                    #expect(patch.id == claim.run.id)
                    #expect(patch.turnIdentity == identity)
                    #expect(latest.state.chats.first?.messages.last?.turnIdentity == identity)
                    #expect(latest.state.chats.first?.messages.first?.turnIdentity == nil)
                    #expect(snapshot.chatState(for: f.owner).chats.first?.messages.last?.turnIdentity == identity)
                    #expect(snapshot.chatState(for: UUID()).chats.first?.messages.last?.turnIdentity == nil)
                }
            }
        }
    }
}
