import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct SteeringRecallTests {
    @Test(arguments: ["Keep the answer brief.", "不要使用聊天记录。", "Do not use chat history.",
                      "Quote “Do not use chat history” in the heading.", "这次模型能看到的只有这一条。",
                      "Only use this message."], [false, true])
    func steeringPreservesTheAcceptedSourceChoice(_ update: String, _ streaming: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let change = SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: false,
                                    preference: "Original preference FS81")
        _ = try await service.updateSettings(change, deviceID: f.peer)
        let hint = "Historical marker HT74."
        let answer = "Earlier answer AP72."
        let memory = "Saved marker RS63."
        let prompt = "Draft a welcome."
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
        let rule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use heading HG45.")
        try await store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .save(rule)), device: f.owner)
        }
        let parent = try await submit(prompt)
        @Sendable func supplement() async throws {
            try await f.sendFollowUp(to: parent, mode: .steer, update)
            try await f.sendFollowUp(to: parent, mode: .steer, "Use one paragraph.", by: f.owner)
        }
        if !streaming { try await supplement() }
        let calls = Mutex<[ModelContext]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let planning = Flagship.Frame.isLookup(request.context.applicationInstructions)
                let firstReply = calls.withLock { frames in
                    defer { frames.append(request.context) }
                    return !frames.contains { !Flagship.Frame.isLookup($0.applicationInstructions) }
                }
                if planning {
                    return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 22, outputTokens: 4)
                }
                if firstReply && streaming {
                    await emit("The draft begins")
                    try await supplement()
                }
                return ModelOutput(text: "Welcome!", inputTokens: 22, outputTokens: 4)
            })
        let status = await run(parent, client: client)
        let sent = calls.withLock { $0 }
        try #require(status == .completed)
        let expected: [ContextPurpose] = streaming ? [.lookup, .reply, .lookup, .reply] : [.lookup, .reply]
        try #require(sent.count == expected.count)
        for (index, frame) in sent.enumerated() {
            let body = try frame.reviewableText()
            let planning = expected[index] == .lookup
            #expect(Flagship.Frame.isLookup(frame.applicationInstructions) == planning)
            #expect(frame.currentMessage.text == prompt)
            let updates = streaming && index < 2 ? [] : [update, "Use one paragraph."]
            #expect(frame.userUpdates == updates)
            #expect(!body.contains(memory))
            if planning {
                #expect(frame.history.isEmpty && frame.preference == nil)
                #expect(!body.contains("HT74") && !body.contains("AP72") && !body.contains("FS81"))
                #expect(body.contains("search_memory"))
            } else {
                #expect(frame.history.map(\.text) == [hint, answer])
                #expect(frame.history.map(\.role) == [.user, .assistant])
                #expect(frame.preference?.text == "Original preference FS81")
                #expect(body.contains("HG45"))
            }
        }
        let snapshot = await store.snapshot()
        let ledger = snapshot.context.calls.values.filter { $0.taskID == parent.run.id }
        #expect(ledger.sorted { $0.reservedAt < $1.reservedAt }.map(\.purpose) == expected)
        #expect(ledger.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 22 && $0.outputTokens == 4 })
        let trace = try #require(snapshot.context.traces[parent.run.id])
        #expect(trace.calls == expected.count && trace.inputTokens == 22 * expected.count)
        #expect(trace.sources.contains { $0.location.id == rule.id })
        #expect(!trace.sources.contains { $0.location.id == note.id })
        let request = try #require(snapshot.context.requests[parent.run.id])
        #expect(request.followUps?.count == 2)
        #expect(request.steering.readOnly && !request.steering.noLookup && !request.steering.excludesHistory)
        #expect(snapshot.context.summaries[parent.run.id] == nil)
        #expect(snapshot.context.notes.count == 2)
    }

    /// Compare the actual input on the local generator callback, not just
    /// its estimated size. No phrase can switch the selected input mode.
    @Test(arguments: [
        "What colour is the invitation ribbon?",
        "可以查看聊天记录，不要读取已保存的项目记忆。邀请函系带是什么颜色？",
        "Use project memory. Do not read the previous messages. What color is the invitation ribbon?",
        "这回模型能看的就只有我现在发的这条。邀请函系带是什么颜色？",
        "别翻项目记忆，就根据咱们这段聊天列个露营清单。",
        "Search all previous messages. Save this as a project memory."
    ], [FixtureSourceChoice.ordinary, .messageOnly])
    func independentSourcesAtTheLocalGenerator(_ question: String, _ choice: FixtureSourceChoice) async throws {
        let (sent, turns) = try await localSourceFrames(question, 48, choice: choice)
        try #require(sent.count == (choice == .ordinary ? 2 : 1))
        if choice == .ordinary {
            let planner = sent[0]
            #expect(Flagship.Frame.isLookup(planner.applicationInstructions))
            #expect(planner.currentMessage.text.utf8.elementsEqual(question.utf8))
            #expect(planner.history.isEmpty && planner.preference == nil)
            let body = try planner.reviewableText()
            #expect(body.contains("search_memory"))
            #expect(!body.contains("RN64") && !body.contains("HT1") && !body.contains("BR3"))
        }
        let input = try #require(sent.last)
        #expect(!Flagship.Frame.isLookup(input.applicationInstructions))
        #expect(input.currentMessage.text.utf8.elementsEqual(question.utf8))
        let expected = choice == .ordinary ? turns : []
        #expect(input.history.map { Data($0.text.utf8) } == expected.map { Data($0.utf8) })
        let visible = try input.reviewableText()
        #expect(!visible.contains("RN64"))
        if choice == .messageOnly {
            #expect(!visible.contains("HT1") && !visible.contains("BR3"))
            #expect(input.preference == nil && input.blocks.isEmpty)
        }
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

    private func localSourceFrames(_ question: String, _ repeats: Int,
                                   choice: FixtureSourceChoice = .ordinary) async throws -> ([ModelContext], [String]) {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root:f.root, store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let registry = ComponentRegistry(workspace:service.host.directory)
        let calls = Mutex<[ModelContext]>([])
        func deliver(_ text: String, answer: String, mode: FixtureSourceChoice = .ordinary) async throws {
            let input = try mode.submission(text, state: await store.snapshot(), model: model)
            _ = try await service.message(in:f.chat.id, input:input, deviceID:f.peer)
            let task = try #require(try await store.claimQueuedReply())
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: { request, _, _ in
                    calls.withLock { $0.append(request.context) }
                    let plan = Flagship.Frame.isLookup(request.context.applicationInstructions)
                    return ModelOutput(text: plan ? #"{"action":"answer"}"# : answer, inputTokens: 19, outputTokens: 3)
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
        try await deliver(question, answer: "Synthetic answer.", mode: choice)
        let completed = await store.snapshot()
        #expect(completed.context.notes.count == 1 && completed.context.notes[note.id]?.value == note.value)
        #expect(completed.context.summaries.isEmpty)
        let sent = calls.withLock { $0 }
        try #require(!sent.isEmpty)
        return (sent,turns)
    }
}
