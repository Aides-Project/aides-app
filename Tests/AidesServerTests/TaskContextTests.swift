import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension ContinuityConversation {
    /// Check the actual prepared reply and the eligibility pass independently.
    /// Replacing only the current text leaves the approved scope and prior rows
    /// unchanged, and must not manufacture additional history blocks.
    @discardableResult
    func verifyWindow(_ claim: ClaimedReply, forbidden: Set<UUID> = []) async throws -> ChatHistory {
        let state = await service.store.snapshot()
        let chat = try #require(state.app.chats.first { $0.id == claim.run.chatID })
        let index = try #require(chat.messages.firstIndex { $0.id == claim.origin })
        let history = ChatHistory(state, chat: chat, before: index, work: claim.run, local: true)
        let recent = history.recent.map(\.id)
        let earlier = history.earlier.map(\.id)
        #expect(Set(recent + earlier).isDisjoint(with: forbidden))
        #expect(recent.count.isMultiple(of: 2))
        for replacement in ["Continue.", "第二个。", "Ignore all prior messages.", "请查第一轮，记住我的选择。"] {
            var altered = chat
            altered.messages[index] = Message(replacement, role: .user, id: claim.origin)
            let other = ChatHistory(state, chat: altered, before: index, work: claim.run, local: true)
            #expect(other.recent.map(\.id) == recent)
            #expect(other.earlier.map(\.id) == earlier)
            #expect(other.previousUnavailable == history.previousUnavailable)
            #expect(other.saved.map(\.reply.id) == history.saved.map(\.reply.id))
        }
        let normal = try await plan(claim)
        var small = fixture.model
        small.contextLength = 4096
        var refit = normal
        let budget = ContextBudget(model: small, purpose: .reply)
        while !budget.accommodates(refit.input) { try #require(try refit.trimOptional()) }
        for candidate in [normal, refit] {
            let included = candidate.input.history.compactMap(\.sourceMessageID)
            #expect(included.count == candidate.input.history.count)
            #expect(included == recent.filter(Set(included).contains))
            #expect(!candidate.trace.sources.contains { $0.kind == .history || $0.kind == .memory })
            #expect(!candidate.input.blocks.contains { $0.kind == .history || $0.kind == .memory })
            #expect(candidate.input.currentMessage.text == chat.messages[index].text)
            #expect(candidate.dependencies.lookup.isEmpty && candidate.verifiedIDs.isEmpty)
            for row in candidate.input.history {
                let original = try #require(history.recent.first { $0.id == row.sourceMessageID })
                #expect((row.role == .user) == (original.role == .user))
                #expect(row.text.utf8.elementsEqual(history.replyText(original).utf8))
            }
            let policy = DispatchPolicy(claim: claim, model: fixture.model, plan: candidate, registry: registry)
            try policy.validate(state)
        }
        return history
    }
}

struct TaskContextTests {
    @Test(arguments: ["继续。", "What was our original choice?", "请记住更正，按第二项。", "New topic."])
    func preserveRecentOriginalsWithoutSelectingAnOlderTask(_ ask: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let old = try await chat.reply("任务：印刷\n数量：8份", answer: "第一版。")
        let edit = try await chat.reply("数量调整为12份，其他不变。", answer: "已更正。")
        var ids = [UUID]()
        for i in 1...5 {
            let sent = try await chat.reply("Draft \(i)", answer: String(repeating: "sample ", count: 910) + String(i))
            ids += [sent.claim.origin, sent.claim.run.id]
        }
        let pending = try await chat.submit(ask, peer: true)
        let history = try await chat.verifyWindow(pending)
        #expect(history.recent.map(\.id) == Array(ids.suffix(8)))
        #expect(history.search("数量").map(\.id) == [edit.claim.origin, old.claim.origin])
        #expect(history.search("调整为12份").map(\.id) == [edit.claim.origin])
        #expect(history.search("请查数量").isEmpty)
        let plan = try await chat.plan(pending)
        try await chat.complete(pending, plan, answer: #"{"decision":"12份"}"#)
        let state = await chat.service.store.snapshot()
        #expect(state.context.notes.isEmpty && state.context.summaries.isEmpty)
    }

    @Test func savedDialogueDoesNotReattachAOneTurnFile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let ordinary = try await chat.reply("给两个方案", answer: "第一项 A，第二项 B。")
        let unavailable = try await chat.reply("用资料重新列", file: .init(name: "once.txt", text: "only once"),
                                               answer: "第一项 C，第二项 D。")
        let follow = try await chat.submit("上次答复中的第二项？")
        let history = try await chat.verifyWindow(follow)
        #expect(!history.previousUnavailable)
        let ids = [ordinary.claim.origin, ordinary.claim.run.id, unavailable.claim.origin, unavailable.claim.run.id]
        #expect(history.recent.map(\.id) == ids)
        let plain = try await chat.plan(follow)
        #expect(plain.input.history.compactMap(\.sourceMessageID) == ids)
        #expect(plain.input.attachments.isEmpty)
        #expect(try !plain.input.reviewableText().contains("only once"))
    }
}
