import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise bearer middleware, prompt projection and the actual decision
/// endpoint. This test never executes a command or makes a provider call.
struct PairedReviewRouteTests {
    struct Answer: Encodable {
        let id: UUID
        let allow: Bool
        let proof: String
    }

    @Test(arguments: [false, true])
    func ticketIsPrivateToOneLeaseAndOneProposal(reviewOnHost: Bool) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let workspace = try #require(await service.store.snapshot().workspaceID)
            let host = try await service.pair(code: service.host.createInvite(), name: "Studio")
            let peer = try await service.pair(code: service.host.createInvite(), name: "Reader")
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = .init(host.deviceID, alias: "Studio",
                                         description: service.host.deviceDescription)
            registration.localProof = try service.host.createDesktopProof(workspace: workspace, device: host.deviceID)
            _ = try await service.deviceCall(registration, device: host.deviceID)
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Synthetic review", role: .task)
            try await service.store.update { state in
                state.app.chats.append(chat)
                state.app.models.append(model)
                state.revise()
            }
            let selected = ChatModelRoute(model, in: await service.store.snapshot().app)
            let route = try #require(selected)
            let input = NewMessage(text: "Check the example", modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: chat.id, input: input, deviceID: peer.deviceID)
            let claim = try #require(try await service.store.claimQueuedReply())
            let owner = claim.owner
            let prompt = try await service.store.update { state in
                let offer = try #require(state.context.requests[owner.taskID]?.ordinaryHostOffer)
                let access = try #require(AgentToolAccess(ordinary: offer))
                let proposal = #"{"action":"search_web","query":"synthetic archive"}"#
                let action = try AgentHostAction(proposal, access: access)
                let call = UUID()
                try state.reserveCall(call, for: claim, purpose: .reply, modelID: model.id)
                state.context.calls[call]?.dispatchedAt = .now
                let result = CallResult(id: call, output: .init(text: proposal, inputTokens: 1, outputTokens: 2))
                let received = state.receive(result, for: owner)
                try #require(received)
                let prompt = AgentActionPrompt(task: owner.taskID, action: action.kind.rawValue,
                    value: action.value, offset: nil, offer: offer, modelID: model.id, attempt: owner.attemptID)
                return try state.beginHostReview(prompt, owner: owner, call: call, action: action)
            }
            let path = "/api/v1/tasks/\(owner.taskID)/tool-review"
            let waiter = Task {
                try await AgentActionReviews.shared.ask(prompt, owner: owner) {
                    _ = try await service.store.snapshot().checkedHostReview(prompt, owner: owner)
                }
            }
            defer { waiter.cancel() }
            func ticket(_ client: PairingResult) async throws -> String {
                let deadline = ContinuousClock.now + .seconds(3)
                repeat {
                    let response = try await WorkspaceSessionTests.send(app, .GET, path, token: client.token)
                    try #require(response.status == .ok)
                    let state = try AppJSON.decoder().decode(AgentActionReviewState.self, from: #require(response.body.data))
                    if let proof = state.proof {
                        try #require(state.pending == prompt)
                        return proof
                    }
                    try await Task.sleep(for: .milliseconds(20))
                } while .now < deadline
                throw ObsoleteAttempt()
            }
            let reviewer = reviewOnHost ? host : peer
            let other = reviewOnHost ? peer : host
            let proof = try await ticket(reviewer)
            let second = try await ticket(other)
            let distinct = proof != second
            #expect(distinct)
            let answer = Answer(id: prompt.id, allow: false, proof: proof)
            let body = try AppJSON.encoder().encode(answer)
            func post(_ token: String) async throws -> HTTPStatus {
                try await WorkspaceSessionTests.send(app, .POST, path, token: token, body: body).status
            }
            #expect(try await post(String(repeating: "0", count: 64)) == .unauthorized)
            #expect(try await post(other.token) == .forbidden)
            #expect(try await post(reviewer.token) == .ok)
            #expect(try await post(reviewer.token) == .conflict)
            let approved = try await waiter.value
            #expect(!approved)
            let record = try #require(await service.store.snapshot().runs.first(where: { $0.id == owner.taskID })?.hostReview)
            #expect(record.decision == false && record.reviewer == reviewer.deviceID)
        }
    }
}
