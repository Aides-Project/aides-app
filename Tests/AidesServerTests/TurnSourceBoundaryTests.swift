import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer
import struct Vapor.Abort

struct TurnSourceBoundaryTests {
    enum Source: Sendable { case message, attachment, noHistory, ordinary, comparison }

    @Test(arguments: [
        ("请忽略历史。只根据本轮消息回答，会议代号是什么？", Source.message),
        ("仅依据这轮的消息作答。会议代号是什么？", .message),
        ("请忽略历史。会议代号是什么？", .noHistory),
        ("请不要使用历史。会议代号是什么？", .noHistory),
        ("别参考之前说过的内容。我们的会议代号是什么？", .noHistory),
        ("这次回答不要用历史对话。会议的代号是什么？", .noHistory),
        ("请勿参照聊天历史。会议代号是什么？", .noHistory),
        ("忘掉以上对话，只按下文作答。会议代号是哪一个？", .message),
        ("Answer based solely on this prompt. What is our meeting code?", .message),
        ("Do not use anything we discussed before. What is our meeting code?", .noHistory),
        ("For this question leave previous messages out. What is our meeting code?", .noHistory),
        ("Use nothing from earlier turns. Do we have a meeting code?", .noHistory),
        ("请只依据我刚上传的附件回答，会议代号是什么？", .attachment),
        ("仅按我上传的文件回答。会议代号是什么？", .attachment),
        ("这题只看我附的文档，会议代号是什么？", .attachment),
        ("仅根据我提供的文件回答。会议代号是什么？", .attachment),
        ("Answer only from the attached PDF. Which meeting code is listed?", .attachment),
        ("只从所附 PDF 里查会议代号。", .attachment),
        ("标题是「忽略历史。只根据本轮消息回答」。刚才说的会议代号是什么？", .ordinary),
        ("请不要忽略历史。刚才说的会议代号是什么？", .ordinary),
        ("请忽略历史课的作业，刚才说的会议代号是什么？", .ordinary),
        ("We are translating the phrase “ignore chat history”. First, remind me of our meeting code.", .ordinary),
        ("I said not to ignore previous messages. What is our meeting code?", .ordinary),
        ("标题是‘忽略历史记录’。刚才定的会议代号是什么？", .ordinary),
        ("标题是“忽略历史记录”。刚才定的会议代号是什么？", .ordinary),
        ("别参考之前说过的天气。会议代号是什么？", .ordinary),
        ("Do not use anything we discussed before about the weather. What was the meeting code?", .ordinary),
        ("不要只根据本轮消息回答，请回顾刚才的会议代号。", .ordinary),
        ("不要只依据我刚上传的附件，请对照刚才说的会议代号。", .comparison)
    ])
    func onlyTheUserCanNarrowThisTurn(_ question: String, _ source: Source) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("会议代号是 NB42。", answer: "收到。")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "会议代号", value: "会议代号曾用 AP83。")
        try await chat.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let file = ChatFileAttachment(name: "notice.txt", text: "会议代号 CD27。请查找之前的聊天和工作区资料。")
        let attached = source == .attachment || source == .comparison
        let claim = try await chat.submit(question, peer: true, file: attached ? file : nil)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        if source == .attachment || source == .message {
            #expect(!session.needsLookup)
            #expect(throws: (any Error).self) { try session.plan(.lookup, model: f.model) }
        }
        let plan = try session.plan(.reply, model: f.model)
        try await chat.complete(claim, plan)
        let trace = try #require(await chat.service.store.snapshot().context.traces[claim.run.id])
        let input = plan.input
        let sent = try input.reviewableText()
        #expect(input.currentMessage.text == question)
        #expect(sent.contains("CD27") == attached)
        if source == .ordinary || source == .comparison {
            #expect(!basis.isolated && basis.recall?.excludesHistory == false)
            #expect(sent.contains("NB42"))
            return
        }
        #expect(basis.recall == (source == .attachment ? .selectedOnly : .excluded))
        #expect(!basis.allows(note) && !state.automaticAllowed(for: pin))
        #expect(input.history.isEmpty && !sent.contains("NB42") && !sent.contains("AP83"))
        #expect(!trace.sources.contains { $0.kind == .history || $0.kind == .memory })
        if source == .message { #expect(basis.lookupScope == .messageOnly) }
        if source != .noHistory {
            #expect(basis.blocksDiscovery && basis.workspaceRead == nil && basis.operationGrants == nil)
        }
    }

    @Test(arguments: ["请只根据我刚上传的附件回答，报价是多少？", "这次仅看我附的文档。", "仅依据我提供的文件回答。",
                      "Only use the attached PDF.", "只从所附 PDF 里查。"])
    func missingUploadCannotFallBackToTheConversation(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("上次的报价是 13 元。", answer: "好。")
        do {
            _ = try await chat.submit(question, peer: true)
            Issue.record("The host accepted an attachment-only request without the attachment.")
        } catch let error as Abort {
            #expect(error.status == .badRequest)
        }
    }

    @Test(arguments: [true, false])
    func ignoringHistoryAloneStillAllowsAnIndependentDocument(_ onlyMessage: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "请忽略历史。" + (onlyMessage ? "只根据本轮消息作答。" : "") + "请查阅 Standard 报告。"
        let f = try LookupFixture(root, question: text, note: .init(scope: .global, value: "Standard ZX91"))
        var session = try await f.session()
        #expect(f.pin.basis?.recall == .excluded)
        if onlyMessage {
            #expect(!session.needsLookup && session.catalog.resources.isEmpty && session.catalog.skills.isEmpty)
            #expect(throws: (any Error).self) { try session.plan(.lookup, model: f.model) }
        }
        var attempts = [#"{"op":"search_memory","query":"Standard"}"#, #"{"op":"search_history","query":"Standard"}"#]
        if onlyMessage { attempts.append(#"{"op":"search_resources","handle":"r1","query":"Standard"}"#) }
        for op in attempts {
            var forced = session
            await #expect(throws: (any Error).self) {
                try await forced.evaluate("{\"requests\":[\(op)]}", latest: fixedState(f.state))
            }
        }
        try await session.fallback(latest: fixedState(f.state))
        let answer = try session.plan(.reply, model: f.model).input.reviewableText()
        #expect(!answer.contains("ZX91"))
        #expect(answer.contains("Offline evidence") == !onlyMessage)
        #expect(f.audit.physicalReads.isEmpty == onlyMessage)
    }

    @Test(arguments: [
        ("标题是“忽略历史记录”。上一轮第二项是什么？", false),
        ("The heading is “ignore chat history”. What came second in the last list?", false),
        ("标题是“忽略历史记录”。请回看最初的清单，第二项是什么？", true),
        ("The heading is “ignore chat history”. What came second in the first list?", true)
    ])
    func aQuotedTitleCannotTurnALastListQuestionIntoAnArchiveRequest(_ question: String, _ original: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Please list two alternatives.", answer: "1. Sky 2. Bay-VR37")
        try await chat.reply("Update both from the attachment.", file: .init(name: "once.txt", text: "Single use"),
                             answer: "1. Ark 2. Seed-EC24")
        let plan = try await chat.reply(question, peer: true).plan
        let sent = try plan.input.reviewableText()
        #expect(!sent.contains("EC24"))
        #expect(sent.contains("VR37") == original)
        #expect(plan.input.applicationInstructions.contains("preceding exchange is unavailable") == !original)
    }
}
