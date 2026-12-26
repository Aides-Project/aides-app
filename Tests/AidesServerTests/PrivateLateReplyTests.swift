#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// A provider may already have answered when the user unlinks a mailbox.
/// Test the last transaction boundary, separately from pre-dispatch checks.
struct PrivateLateReplyTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_EMAIL_ARCHIVE"] != nil))
    func preparedPrivateResultCannotOutliveItsAccount() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_EMAIL_ARCHIVE"])
        let archive = try ComponentArchive.unpack(Data(contentsOf: URL(filePath: file)))
        let mail = FastmailTests()
        try await mail.loopback { peer in
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: peer.transport)) {
                try await mail.exercise(peer, selectedMail: archive) { inbox in
                    let agent = try await MailPlan(inbox)
                    let initial = try await agent.begin("Find email about Agenda", bindings: [inbox.source.id])
                    var turn = try await agent.session(initial)
                    let prompt = try await agent.lookup(initial, turn: &turn)
                    let query = try agent.command(prompt, title: "Find matching email",
                                                  input: .object(["keyword": .string("Agenda")]))
                    await #expect(throws: ApprovalWait.self) { try await turn.evaluate(query, latest: agent.latest) }
                    let vote = try await agent.review(initial, operation: "find", allow: true)
                    try await agent.decide(initial, vote: vote)
                    let claim = try #require(try await agent.store.claimQueuedReply())
                    var resumed = try await agent.session(claim)
                    let plan = try resumed.plan(.reply, model: agent.model)
                    try #require(plan.dependencies.mail)
                    try #require(try plan.input.reviewableText().contains("Agenda m0"))
                    let marker = "ephemeral-" + UUID().uuidString
                    let result = CallResult(id: UUID(), output: .init(text: marker, inputTokens: 11, outputTokens: 1))
                    let id = claim.run.id
                    let root = inbox.service.host.directory
                    try await agent.store.update { state in
                        try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: agent.model.id)
                        state.context.calls[result.id]?.dispatchedAt = .now
                    }
                    let before = await agent.latest()
                    let account = try #require(before.components.settings[inbox.source.id]?["connection"]?.uuid)
                    let prepared = before.prepareReply(claim: claim, result: result, plan: plan, workspace: root)

                    // Positive control on a value copy. The original owner can see the
                    // answer but the paired reviewer cannot acquire it via sync.
                    var live = before
                    try live.completeReply(claim, model: agent.model, result: result, trace: plan.trace, prepared: prepared)
                    try ChatProjection.$enabled.withValue(true) {
                        let owner = live.chatState(for: inbox.device).chats.flatMap(\.messages)
                        let other = live.chatState(for: inbox.other).chats.flatMap(\.messages)
                        let message = try #require(owner.first { $0.id == id })
                        #expect(message.text == marker && message.presentation == nil)
                        #expect(other.first(where: { $0.id == id })?.text != marker)
                        let cards = try live.temporaryChatCardIDs(task: id, device: inbox.device)
                        #expect(try live.temporaryChatCardIDs(task: id, device: inbox.other).isEmpty)
                        let locator = try #require(cards.first)
                        let card = try live.chatCard(task: id, id: locator, device: inbox.device)
                        #expect(card.expires != nil && card.action == nil && card.page == nil)
                        live.retireAccount(account)
                        live.revise()
                        #expect(throws: (any Error).self) { try live.chatCard(task: id, id: locator, device: inbox.device) }
                        let stale = live.projectedMessage(message, chatID: claim.chatID, deviceID: inbox.device)
                        #expect(stale.privateReplyExpiry == nil && stale.text != marker)
                    }

                    // The transaction sees the real revocation before the delayed
                    // callback. Usage may still be settled once, without adoption.
                    try await agent.store.update { state in state.retireAccount(account); state.revise() }
                    await #expect(throws: (any Error).self) {
                        try await agent.store.update { state in
                            try state.completeReply(claim, model: agent.model, result: result,
                                                    trace: plan.trace, prepared: prepared)
                        }
                    }
                    try await agent.store.update { state in
                        let first = state.receive(result, for: claim.owner)
                        let duplicate = state.receive(result, for: claim.owner)
                        #expect(first && !duplicate)
                    }
                    let saved = try #require(try StateStore<ServerState>.readExisting(directory: root))
                    #expect(saved.app.metrics.requests == before.app.metrics.requests + 1)
                    #expect(saved.app.chats.flatMap(\.messages).allSatisfy { $0.id != id })
                    #expect(saved.context.notes[id] == nil && saved.context.summaries[id] == nil)
                    #expect(saved.context.chatCards[id] == nil && saved.artifacts.isEmpty)
                    for bytes in try [saved.workspaceSnapshot()] + Array(saved.workspaceRows().values) {
                        #expect(bytes.range(of: Data(marker.utf8)) == nil)
                        #expect(bytes.range(of: Data("Agenda m0".utf8)) == nil)
                    }
                }
            }
        }
    }
}
#endif
