import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct SteeringRecallTests {
    @Test(arguments: ["不要使用聊天记录。", "Do not use chat history.", "Quote “Do not use chat history” in the heading."],
          [false, true])
    func recheckEveryDispatchAfterAnExclusion(_ update: String, _ streaming: Bool) async throws {
        try await exercise(update, streaming)
    }

    @Test(arguments: ["这次模型能看到的只有这一条。", "Only use this message."], [false, true])
    func aLaterExclusiveMessageCannotReplayTheOriginal(_ update: String, _ streaming: Bool) async throws {
        try await exercise(update, streaming, exclusive: true)
    }

    private func exercise(_ update: String, _ streaming: Bool, exclusive: Bool = false) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        if exclusive {
            let change = SettingsChange(defaultModelID:nil, reviewModelID:nil, clearReviewModel:false,
                                        preference:"Original preference FS81")
            _ = try await service.updateSettings(change, deviceID:f.peer)
        }
        let hint = "Historical marker HT74."
        let answer = "Earlier answer AP72."
        let memory = "Saved marker RS63."
        let prompt = "Draft a welcome."
        let excludes = !update.hasPrefix("Quote")
        @Sendable func submit(_ text: String) async throws -> ClaimedReply {
            let input = NewMessage(text: text, modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
            return try #require(try await store.claimQueuedReply())
        }
        let first = try await submit(hint)
        let registry = ComponentRegistry(workspace: service.host.directory)
        func run(_ task: ClaimedReply, client: ModelClient) async -> WorkStatus {
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: library.library, client: client)
            return await AgentRuntime(task, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: registry, useLoop: true).run()
        }
        let seed = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { _, _, _ in ModelOutput(text: answer, inputTokens: 11, outputTokens: 4) })
        try #require(await run(first, client: seed) == .completed)
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "welcome", value: memory)
        try await store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        if exclusive {
            let rule = ContextNote(scope:.project(f.project.id), type:.instruction, value:"Use heading HG45.")
            try await store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .save(rule)), device:f.owner)
            }
        }
        let parent = try await submit(prompt)
        @Sendable func supplement() async throws {
            try await f.sendFollowUp(to: parent, mode: .steer, update)
            if !exclusive {
                try await f.sendFollowUp(to: parent, mode: .steer, "Keep it brief.", by: f.owner)
            }
        }
        if !streaming { try await supplement() }
        let calls = Mutex<[ModelContext]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let first = calls.withLock { $0.append(request.context); return $0.count == 1 }
                if first && streaming {
                    await emit("The draft begins")
                    try await supplement()
                }
                return ModelOutput(text: "Welcome!", inputTokens: 22, outputTokens: 4)
            })
        let status = await run(parent, client: client)
        let sent = calls.withLock { $0 }
        if exclusive {
            let state = await store.snapshot()
            #expect(state.context.requests[parent.run.id]?.followUps?.count == 1)
            #expect(status != .completed)
            #expect(sent.count == (streaming ? 1 : 0))
            if let earlier = sent.first {
                #expect(earlier.preference?.text == "Original preference FS81")
                #expect(try earlier.reviewableText().contains("HG45"))
            }
            return
        }
        try #require(status == .completed)
        try #require(sent.count == (streaming ? 2 : 1))
        if streaming {
            let old = try sent[0].reviewableText()
            #expect(old.contains(hint) && old.contains(answer) && old.contains(memory))
        }
        let latest = try #require(sent.last)
        let actual = try latest.reviewableText()
        #expect(latest.currentMessage.text == prompt && latest.userUpdates == [update, "Keep it brief."])
        for text in [hint, answer, memory] { #expect(actual.contains(text) == !excludes) }
        let snapshot = await store.snapshot()
        let trace = try #require(snapshot.context.traces[parent.run.id])
        #expect(trace.sources.contains { $0.location.id == note.id } == !excludes)
        if excludes {
            #expect(latest.history.isEmpty && latest.excerpts.isEmpty)
            #expect(!trace.sources.contains { $0.kind == .history || $0.kind == .memory })
            #expect(snapshot.context.requests[parent.run.id]?.steering.noLookup == true)
        }
    }
}

extension SteeringRecallTests {
    enum SourceUse: CaseIterable, Sendable {
        case history, fact, neither, chatOnly
        var question: String {
            switch self {
            case .chatOnly: return "Use only our chat history. What colour is the invitation ribbon?"
            case .history: return "可以查看聊天记录，不要读取已保存的项目记忆。邀请函系带是什么颜色？"
            case .fact: return "Use project memory. Do not read the previous messages. What color is the invitation ribbon?"
            case .neither: return "这回模型能看的就只有我现在发的这条。邀请函系带是什么颜色？"
            }
        }
    }

    /// Compare the local generator's actual input after planning and dispatch
    /// with the submitted bytes. Estimated token totals cannot prove inclusion.
    @Test(arguments: SourceUse.allCases, [1, 48])
    func independentSourcesAtTheLocalGenerator(_ use: SourceUse, _ repeats: Int) async throws {
        let (sent,turns) = try await localSourceFrames(use.question,repeats)
        let input = try #require(sent.last)
        #expect(input.currentMessage.text == use.question)
        let usingHistory = use == .history || use == .chatOnly
        #expect(input.history.map { Data($0.text.utf8) } == (usingHistory ? turns.map { Data($0.utf8) } : []))
        #expect(try input.reviewableText().contains("RN64") == (use == .fact))
        for frame in sent {
            let wire = try frame.reviewableText()
            if !usingHistory {
                #expect(frame.history.isEmpty)
                #expect(!wire.contains("HT1") && !wire.contains("BR3"))
            }
            if use != .fact { #expect(!wire.contains("RN64")) }
        }
        print("local-sources mode=\(use) size=\(repeats) frames=\(sent.count) turns=\(input.history.count) bytes=\(input.history.reduce(0) { $0 + $1.text.utf8.count })")
    }

    @Test(arguments: ["帮我想想上次给读书会定的主题。聊天可以往回看，别把这次的回答存进项目记忆。",
                      "别翻项目记忆，就根据咱们这段聊天列个露营清单。"])
    func dialoguePermissionDoesNotReopenSavedFacts(_ question: String) async throws {
        let (sent, turns) = try await localSourceFrames(question, 1)
        try #require(sent.count == 1)
        let input = try #require(sent.last)
        #expect(input.history.map(\.text) == turns)
        #expect(input.currentMessage.text == question)
        let wire = try input.reviewableText()
        #expect(!wire.contains("RN64"))
    }

    @Test func untouchedSourcesAreNotInputs() async throws {
        let suffix = " What color is the invitation ribbon?"
        let untouched = "Go ahead and check the old chats. Leave the project's saved memories alone."
        let (sent, history) = try await localSourceFrames(untouched + suffix, 1)
        let latest = try #require(sent.last)
        #expect(latest.history.map(\.text) == history)
        for frame in sent {
            #expect(try !frame.reviewableText().contains("RN64"))
        }
        let inverse = RecallDirections("Leave previous conversations alone. Please consult project memory.")
        #expect(inverse.excludeChat && !inverse.excludeSaved && inverse.consultFacts)
        let changes = RecallDirections("Please consult project memory. Leave project memory unchanged.")
        #expect(changes.prohibitSave && !changes.excludeSaved)
        let quote = RecallDirections("Translate “Leave project memory alone.”")
        #expect(!quote.excludeSaved)
    }

    /// Input is a synthetic array of {ask} with no expected answers. Vary
    /// only the length of the three fixed exchanges. Each arm has a new
    /// store, a paired sender, and the same user-saved project fact.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_LOCAL_SOURCE_REPLAY"] != nil))
    func replayLocalSources() async throws {
        struct Item: Decodable { let ask: String }
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOCAL_SOURCE_REPLAY"])
        let bytes = try Data(contentsOf:URL(fileURLWithPath:path))
        try #require(bytes.count <= 150_000)
        let rows = try JSONDecoder().decode([Item].self,from:bytes)
        try #require((1...100).contains(rows.count))
        for (index,row) in rows.enumerated() {
            try #require((1...2048).contains(row.ask.utf8.count))
            for repeats in [1,48] {
                let (sent,turns) = try await localSourceFrames(row.ask,repeats)
                let input = try #require(sent.last)
                let expected = turns.map { Data($0.utf8) }
                let history = input.history.map { Data($0.text.utf8) }
                let exact = history == expected
                let question = input.currentMessage.text.utf8.elementsEqual(row.ask.utf8)
                let wire = try sent.map { try $0.reviewableText() }
                let chat = wire.contains { text in (1...3).contains { text.contains("HT\($0)") || text.contains("BR\($0)") } }
                let fact = wire.contains { $0.contains("RN64") }
                let total = history.reduce(0) { $0 + $1.count }
                print("source-wire n=\(index) size=\(repeats) frames=\(sent.count) question=\(question) exact=\(exact) turns=\(history.count) bytes=\(total) chat=\(chat) fact=\(fact)")
                #expect(question)
            }
        }
    }

    private func localSourceFrames(_ question: String, _ repeats: Int) async throws -> ([ModelContext],[String]) {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root:f.root, store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let registry = ComponentRegistry(workspace:service.host.directory)
        let calls = Mutex<[ModelContext]>([])
        func deliver(_ text: String, answer: String) async throws {
            let input = NewMessage(text:text, modelID:model.id, approveCloud:false, cloudPreferenceRevision:nil,
                computerObservation:nil, attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil,
                requestID:UUID())
            _ = try await service.message(in:f.chat.id, input:input, deviceID:f.peer)
            let task = try #require(try await store.claimQueuedReply())
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: { request, _, _ in
                    calls.withLock { $0.append(request.context) }
                    return ModelOutput(text:answer,inputTokens:19,outputTokens:3)
                })
            let gateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,
                                       localModels:library.library,client:client)
            let status = await AgentRuntime(task,gateway:gateway,notifications:ReplyNotifications(),
                                            registry:registry,useLoop:true).run()
            try #require(status == .completed)
        }
        let turns = (1...3).flatMap { i in
            ["The invitation ribbon in chat HT\(i) was blue. " + String(repeating:"abc ",count:repeats) + "End.",
             "Previous response BR\(i)."]
        }
        for index in stride(from:0,to:turns.count,by:2) {
            try await deliver(turns[index],answer:turns[index+1])
        }
        let note = ContextNote(scope:.project(f.project.id),type:.fact,topic:"邀请函系带 invitation ribbon",
                               value:"Invitation ribbon is green RN64.")
        try await store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)),device:f.owner)
        }
        calls.withLock { $0.removeAll() }
        try await deliver(question,answer:"Synthetic answer.")
        let sent = calls.withLock { $0 }
        try #require(!sent.isEmpty)
        return (sent,turns)
    }
}
