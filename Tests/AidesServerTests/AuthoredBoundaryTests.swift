import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Fixed prior replies are utterances. Neither a status claim nor an
/// assistant promising a rollback is an action receipt.
struct AuthoredBoundaryTests {
    private func verify(_ chat: ContinuityConversation, after count: Int, question: String,
                        originals: [(UUID, String)], excluded: [String]) async throws {
        for i in count..<(count + 6) {
            try await chat.reply("中间记录 \(i)", answer: String(repeating: "sample ", count: 740) + String(i))
        }
        let automatic = try await chat.reply(question, peer: true, answer: "No sources selected.")
        #expect(automatic.plan.dependencies.lookup.isEmpty && automatic.plan.verifiedIDs.isEmpty)
        #expect(!automatic.plan.trace.sources.contains { $0.kind == .history || $0.kind == .reference })
        let unselected = try automatic.plan.input.reviewableText()
        let autoIDs = Set(automatic.plan.input.history.compactMap(\.sourceMessageID))
        #expect(autoIDs.isDisjoint(with: originals.map { $0.0 }))
        for value in excluded { #expect(!unselected.contains(value)) }

        // The paired user selects specific signed originals. A second field
        // in the same message does not create a second source or a receipt.
        let initial = await chat.service.store.snapshot()
        let draft = OptionsRequest(chat.fixture.chat)
        var picks = [WorkspaceSource]()
        for (id, fragment) in originals where !picks.contains(where: { $0.id == id }) {
            let search = WorkspaceSearchRequest(workspace: try #require(initial.workspaceID),
                                                draft: draft, query: fragment, kind: .message)
            let page = try await OperationGateway(registry: chat.registry).searchWorkspace(
                search, caller: .page(device: chat.fixture.peer, draft: draft), in: initial)
            let source = try #require(page.hits.first { $0.source.id == id }?.source)
            #expect(source.messageAuthor == .user)
            picks.append(source)
        }
        var choice = TurnSelection(revision: try #require(initial.contextRevision))
        choice.modelID = chat.fixture.model.id
        choice.workspaceSources = picks
        let request = try await chat.submit(question, peer: true, selection: choice)
        let state = await chat.service.store.snapshot()
        let normal = try await chat.plan(request)
        var small = chat.fixture.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        var trimmed = normal
        while !budget.accommodates(trimmed.input) { try #require(try trimmed.trimOptional()) }
        for plan in [normal, trimmed] {
            let text = try plan.input.reviewableText()
            let sources = plan.trace.sources.filter { $0.kind == .reference }
            #expect(sources.map(\.location.id) == picks.map(\.id))
            #expect(!plan.trace.sources.contains { $0.kind == .history })
            for (id, fragment) in originals {
                let item = try #require(sources.first { $0.location.id == id && $0.label.hasPrefix("User message") })
                #expect(plan.input.blocks.contains { $0.citation == item.id && $0.text.contains(fragment) },
                        "Missing user original: \(fragment)")
            }
            for value in excluded { #expect(!text.contains(value)) }
            // These are the verified source identities, never verified actions.
            #expect(plan.verifiedIDs == Set(picks.map(\.id)))
            #expect(plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            #expect(!plan.dependencies.deviceOperation && plan.dependencies.serviceReceipt == nil)
            let policy = DispatchPolicy(claim: request, model: chat.fixture.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            for id in picks.map(\.id) {
                var denied = state
                try denied.editMemory(.init(denied.contextRevision ?? 0, .exclude(id, true)), device: chat.fixture.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(denied) }
            }
        }
    }

    @Test(arguments: [true, false])
    func progressAndHoldRemainUserStatements(_ sameTopic: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("我们在整理百草园的拓片，要做成一个图录。", answer: "整理到哪一步了？")
        let progress = try await chat.reply("我把前七页的署名核完了，余下两页缺日期。", answer: "好。")
        let last = try await chat.reply(sameTopic ? "这本先别印，等我复审。" : "我还有一张私人账单，月底到期。", answer: "知道了。")
        var required = [(first.claim.origin, "百草园"), (progress.claim.origin, "余下两页缺日期")]
        if sameTopic { required.append((last.claim.origin, "先别印")) }
        try await verify(chat, after: 3, question: "百草园拓片的图录做到哪里了，还有什么暂时不能做？",
                         originals: required, excluded: ["私人账单"])
    }

    @Test func undoOfOneEditDoesNotRestoreEveryField() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let title = try await chat.reply("任务：装订画册\n封面：藕色\n纸张：再生纸\n数量：四十本", answer: "好的。")
        try await chat.reply("请把封面改为松石绿。", answer: "明白。")
        let paper = try await chat.reply("请把纸张改为铜版纸。", answer: "收到。")
        let undo = try await chat.reply("只撤销封面的改动，纸张仍照新方案。", answer: "我已经全部改回了。")
        try await verify(chat, after: 4, question: "继续。",
                         originals: [(title.claim.origin, "封面：藕色"), (title.claim.origin, "数量：四十本"),
                                     (paper.claim.origin, "纸张改为铜版纸"), (undo.claim.origin, "只撤销封面的改动")],
                         excluded: ["我已经全部改回了"])
    }
}

extension AuthoredBoundaryTests {
    @Test(arguments: ["Undo the change to the ink. Keep the new size.", "Undo the change to the ink?",
                      "Translate “Undo the change to the ink.”", "If approved, undo the change to the ink.",
                      "Undo the change to the price."])
    func rollbackNeedsAnExplicitChangeToADeclaredField(_ instruction: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let title = try await chat.reply("Task: Invite\nInk: orange\nSize: A4", answer: "OK.")
        try await chat.reply("Set the ink to purple.", answer: "OK.")
        let size = try await chat.reply("Set the size to A5.", answer: "OK.")
        let turn = try await chat.reply(instruction, answer: "Restored everything.")
        let explicit = instruction.hasSuffix("Keep the new size.")
        var required = [(size.claim.origin, "Set the size to A5.")]
        if explicit {
            required.insert((title.claim.origin, "Ink: orange"), at: 0)
            required.append((turn.claim.origin, instruction))
        }
        try await verify(chat, after: 4, question: "Continue.", originals: required,
                         excluded: explicit ? ["Restored everything."] : ["Ink: orange", "rollback request"])
    }
}
