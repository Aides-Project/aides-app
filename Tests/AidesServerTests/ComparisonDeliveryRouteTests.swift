#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise the authenticated /chats and /threads routes in process.
@Suite(.enabled(if: SubagentGrant.available))
struct ComparisonDeliveryRouteTests {
    private func submission(_ state: ServerState, model: ModelProfile, id: UUID, price: Int = 3) throws -> NewMessage {
        var draft = ComparisonDraft(question: "Compare the totals.",
                                    originals: ["Offer A: 5 items at 2.", "Offer B: 4 items at \(price)."], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = model.id
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.subagents = true
        selection.lookup = true
        selection.delivery = delivery
        return NewMessage(text: delivery.question(for: .answer), modelID: model.id, approveCloud: false,
                          cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                          toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                          expectedRoute: route, requestID: id)
    }

    @Test func dedicatedPathIsExclusiveBeforeAndAfterAnAcknowledgement() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Synthetic", role: .task)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            let state = await service.store.snapshot()
            let id = UUID()
            let message = try submission(state, model: model, id: id)
            let payload = try AppJSON.encoder().encode(message)
            let dedicated = "comparison-v2"
            func post(_ group: String, _ action: String, _ body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            func changed(_ edit: (inout NewMessage) -> Void) throws -> Data {
                var copy = message
                edit(&copy)
                return try AppJSON.encoder().encode(copy)
            }

            let legacy = ["messages", "attachment-messages", "selected-messages", "preferred-name", "message-only"]
            let plain = try changed { $0.selection = nil }
            var json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            var fields = try #require(json["selection"] as? [String: Any])
            fields["delivery"] = NSNull()
            json["selection"] = fields
            let explicitNull = try JSONSerialization.data(withJSONObject: json)
            json["selection"] = nil
            json["delivery"] = [:] as [String: String]
            let misplaced = try JSONSerialization.data(withJSONObject: json)
            for group in ["chats", "threads"] {
                for action in legacy {
                    #expect(try await post(group, action, payload) == .badRequest)
                }
                for data in [explicitNull, misplaced] {
                    #expect(try await post(group, "messages", data) == .badRequest)
                    #expect(try await post(group, dedicated, data) == .badRequest)
                }
                #expect(try await post(group, dedicated, plain) == .badRequest)
            }
            var unapproved = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            unapproved["cloudPreferenceRevision"] = 1
            let conflicts = try [
                changed { $0.selection?.delivery = nil },
                changed { $0.selection?.subagents = nil },
                changed { $0.selection?.subagents = false },
                changed { $0.selection?.lookup = false },
                changed { $0.selection?.messageOnly = true },
                changed { $0.selection?.selectedOnly = true },
                changed { $0.selection?.approvePreference = true },
                changed { $0.selection?.approved = [UUID()] },
                changed { $0.selection?.documents = [UUID()] },
                changed { $0.selection?.reference = UUID() },
                changed { $0.selection?.skill = UUID() },
                changed { $0.selection?.record = UUID() },
                changed { $0.selection?.handoffChatID = UUID() },
                changed { $0.selection?.analysisDocuments = [UUID()] },
                changed { $0.selection?.workspaceSources = [] },
                changed { $0.requestID = nil },
                changed { $0.expectedRoute = nil },
                changed { $0.expectedApproval = UUID() },
                changed { $0.targetDevice = sender.deviceID },
                JSONSerialization.data(withJSONObject: unapproved)
            ]
            for data in conflicts { #expect(try await post("chats", dedicated, data) == .badRequest) }
            let rejected = await service.store.snapshot()
            #expect(rejected.runs.isEmpty && rejected.context.requests.isEmpty)
            #expect(rejected.app.chats.first?.messages.isEmpty == true)

            try #require(try await post("chats", dedicated, payload) == .ok)
            #expect(try await post("threads", dedicated, payload) == .ok)
            #expect(try await post("threads", "messages", payload) == .badRequest)
            #expect(try await post("chats", "messages", plain) == .conflict)
            let edited = try submission(state, model: model, id: id, price: 9)
            #expect(try await post("chats", dedicated, AppJSON.encoder().encode(edited)) == .conflict)
            let current = await service.store.snapshot()
            try #require(current.runs.count == 1 && current.app.chats.first?.messages.count == 1)
            let run = current.runs[0]
            #expect(run.submissionID == id)
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionDigest == digest)
            #expect(current.context.requests[run.id]?.selection?.delivery != nil)
            #expect(current.context.calls.isEmpty)
        }
    }
}
#endif
