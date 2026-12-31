import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Isolate CPU work from inference. Real local dispatch, paired sender, library
/// copies, and receipts. The intercepted generator supplies fixed proposals.
struct BudgetDispatchTests {
    private var repeats: Int {
        guard let n = ProcessInfo.processInfo.environment["AIDES_BUDGET_SAMPLES"].flatMap(Int.init),
              (1...30).contains(n) else { return 1 }
        return n
    }

    private static func micros(_ elapsed: Duration) -> Int64 {
        let d = elapsed.components
        return d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000
    }

    enum Case: CaseIterable, Sendable {
        case english, chinese, full, almost, late, expired, firstLate, truncated
        var direct: Bool { self == .english || self == .chinese }
    }

    @Test(arguments: Case.allCases)
    func realCallsAroundTheLookupDeadline(_ scenario: Case) async throws {
        for _ in 0..<(scenario.direct ? repeats : 1) {
            try await run(scenario)
        }
    }

    private func run(_ scenario: Case) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let library = try await ReviewTestLibrary(root: f.root, store: service.store).library
        let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let audit = ReadAudit(.init(workspace: service.host.directory))
        let registry = audit.registry
        let ids = try await service.store.update { state -> [UUID] in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let binding = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(binding)
            let documents = try ["Amber", "Birch", "Cedar"].map { name in
                let bytes = Data("Obsidian \(name) departure.".utf8)
                let doc = LibraryDocument(binding: binding.id, name: name + ".md",
                                          digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                return doc
            }
            state.documents = documents
            return documents.map(\.id)
        }

        let question = switch scenario {
        case .english: "What is seven minus two?"
        case .chinese: "四加六是多少？"
        default: "Review the fixture"
        }
        let message = NewMessage(text: question, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        let start = ContinuousClock.now
        _ = try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
        let admitted = ContinuousClock.now
        let claim = try #require(try await service.store.claimQueuedReply())
        let calls = Mutex(0)
        let received = Mutex<[String]>([])
        let textTime = Mutex<ContinuousClock.Instant?>(nil)
        let elapsed = Mutex(Duration.zero)
        // Move only the monotonic test clock. The planner consumes 11 seconds
        // per call. The second document itself can also miss that call's deadline.
        let clock = LookupClock(now: {
            // A completed local generation starts a separate I/O deadline.
            let io: Duration = scenario == .expired && audit.opened.count >= 2 ? LookupLimits.callDuration : .zero
            return start + elapsed.withLock { $0 } + io
        })
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                if request.maxOutputTokens == ContextPurpose.lookup.outputLimit {
                    let n = calls.withLock { $0 += 1; return $0 }
                    try #require((1...4).contains(n))
                    if n == 1 {
                        let offers = request.context.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "search_resources" }
                        #expect(Set(offers.map(\.name)) == ["Amber.md", "Birch.md", "Cedar.md"])
                        #expect(!request.context.blocks.contains { $0.text.contains("Obsidian") })
                        #expect(audit.physicalReads.isEmpty && audit.opened.isEmpty)
                    }
                    // A normal model can see the directory and decline all
                    // reads. Never send three search proposals for this case.
                    let duration: Duration
                    if scenario == .firstLate || (scenario == .late && n == 3) {
                        duration = LocalLookupWatch.idle
                    } else if scenario == .almost, n == 3 {
                        duration = LocalLookupWatch.idle - .milliseconds(5)
                    } else {
                        duration = .seconds(11)
                    }
                    elapsed.withLock { $0 += duration }
                    if scenario.direct || n == 4 || (scenario == .expired && n == 3) {
                        return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 17, outputTokens: 3)
                    }
                    if scenario == .truncated, n == 3 {
                        throw StoppedLocalDraft(inputTokens: 17, outputTokens: 3, reachedLimit: true)
                    }
                    let handle = try #require(request.context.blocks.flatMap { $0.offers ?? [] }
                        .filter { $0.op == "search_resources" }.dropFirst(n - 1).first?.handle)
                    let text = #"{"requests":[{"op":"search_resources","handle":"\#(handle)","query":"Obsidian"}]}"#
                    return ModelOutput(text: text, inputTokens: 17, outputTokens: 3)
                }
                let refs = request.context.blocks.filter { $0.kind == .reference }.map(\.text)
                received.withLock { $0 = refs }
                let answer = scenario == .english ? "5" : scenario == .chinese ? "10" : "Checked."
                await emit(answer)
                textTime.withLock { $0 = .now }
                return ModelOutput(text: answer, inputTokens: 13, outputTokens: 2)
            })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, clock: clock, useLoop: true).run()
        let done = ContinuousClock.now
        let state = await service.store.snapshot()
        try #require(status == .completed, "\(state.runs.first?.error ?? "No reply")")
        let trace = try #require(state.context.traces[claim.run.id])
        let sent = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        let planned = calls.withLock { $0 }
        let used = received.withLock { $0 }
        let first = try #require(textTime.withLock { $0 })
        let selected = trace.sources.filter { $0.kind == .reference }.map(\.location.id)
        print("budgetRun case=\(scenario) plans=\(planned) opened=\(audit.opened.count) sent=\(selected.count)" +
              " bytes=\(trace.estimatedBytes) admitUS=\(Self.micros(start.duration(to: admitted)))" +
              " textUS=\(Self.micros(start.duration(to: first))) doneUS=\(Self.micros(start.duration(to: done)))")
        #expect(sent.filter { $0.purpose == .reply }.count == 1)
        #expect(sent.filter { $0.purpose == .lookup }.count == planned)
        #expect(sent.allSatisfy { $0.receivedAt != nil } && trace.calls == planned + 1)
        #expect(state.app.metrics.inputTokens == 13 + 17 * planned)
        #expect(trace.inputTokens == state.app.metrics.inputTokens)
        #expect(state.app.metrics.outputTokens == 2 + 3 * planned)
        // Planning, physical reads and values reaching the answer are
        // separate. Even an ignored late result consumes its dispatch.
        let expected: (plans: Int, opened: Int, delivered: Int) = switch scenario {
        case .english, .chinese, .firstLate: (1, 0, 0)
        case .expired: (3, 2, 1)
        case .late, .truncated: (3, 2, 2)
        case .full, .almost: (4, 3, 3)
        }
        #expect(planned == expected.plans)
        if planned == 4 { #expect(elapsed.withLock { $0 } > .seconds(35)) }
        #expect(audit.opened.count == expected.opened)
        #expect(selected.count == expected.delivered && used.count == expected.delivered)
        #expect(Set(selected) == Set(audit.opened.prefix(expected.delivered)))
        #expect(Set(audit.opened).isSubset(of: Set(ids)))
        if expected.opened == 0 {
            #expect(audit.physicalReads.isEmpty)
            #expect(state.app.chats.first { $0.id == f.chat.id }?.messages.last?.text ==
                    (scenario == .english ? "5" : scenario == .chinese ? "10" : "Checked."))
        }
        if [.firstLate, .expired, .late].contains(scenario) { #expect(!trace.omissions.isEmpty) }
    }
}

extension BudgetDispatchTests {
    // Freeze the same classified decision and recent rollback before fitting.
    // No semantic ranking, re-reading, or real model is involved in this test.
    @Test(arguments: [4096, 8192], [4, 56])
    func decisionFit(_ window: Int, _ pairs: Int) throws {
        let model = ModelProfile(name: "Synthetic", kind: .mlx, endpoint: "", model: "fixture", contextLength: window)
        let budget = ContextBudget(model: model, purpose: .reply)
        let prior = [
            ContextBlock(.history, citation: "R1", label: "Earlier user", text: "木门边框采用胡桃色，保留窄边。"),
            ContextBlock(.history, citation: "R2", label: "Requested version", text: "Change the trim to olive."),
            ContextBlock(.history, citation: "R3", label: "Later change", text: "门框颜色再改为红棕。")
        ]
        let rollback = UUID()
        var history: [ModelMessage] = [
            .init(role: .user, text: "Undo only my last change.", sourceMessageID: rollback),
            .init(role: .assistant, text: "Noted.", sourceMessageID: UUID())
        ]
        for n in 0..<pairs {
            history.append(.init(role: .user, text: "Sketch a coastal scene \(n).", sourceMessageID: UUID()))
            let response = String(repeating: "Pebbles glint under a pale moon. ", count: 448 / pairs)
            history.append(.init(role: .assistant, text: response, sourceMessageID: UUID()))
        }
        let input = ModelContext(applicationInstructions: ChatContextPreparation.applicationInstructions, history: history,
            currentMessage: .init(role: .user, text: "What finish did we finally choose for the trim?"))
        let citations = prior.map(\.citation)
        let scores = Dictionary(uniqueKeysWithValues: citations.map { ($0, 1) })
        let protected = Set(citations)
        func fit(protect: Bool) throws -> ModelContext {
            var result = try budget.fit(input, blocks: prior, scores: scores,
                evidence: protect ? protected : [], messages: protect ? [rollback] : [])
            while !budget.accommodates(result) {
                result = try #require(result.discardingOldestOptionalContent())
            }
            return result
        }

        // The existing sequential removal path is the reference for any
        // optimized implementation. Preserve exactly which whole turns survive.
        var reference = input.including(prior, localOnly: true, removalOrder: Array(citations.reversed()))
            .prioritizing(citations: protected, messages: [rollback])
        while !budget.accommodates(reference) {
            reference = try #require(reference.discardingOldestOptionalContent())
        }
        let expected = try reference.reviewableText()
        let ids = reference.history.map(\.sourceMessageID)
        try #require(reference.blocks == prior && ids.contains(rollback))
        for n in 0..<repeats {
            for protect in (n.isMultiple(of: 2) ? [false, true] : [true, false]) {
                let start = ContinuousClock.now
                let result = try fit(protect: protect)
                let elapsed = Self.micros(start.duration(to: .now))
                let kept = result.blocks.count + (result.history.contains { $0.sourceMessageID == rollback } ? 1 : 0)
                print("budgetConflict window=\(window) pairs=\(pairs) protected=\(protect) kept=\(kept)" +
                      " bytes=\(try result.inputBytes()) turns=\(result.history.count / 2) fitUS=\(elapsed)")
                if protect {
                    #expect(try result.reviewableText() == expected)
                    #expect(result.history.map(\.sourceMessageID) == ids)
                    #expect(kept == 4)
                }
            }
        }
    }
}

extension BudgetDispatchTests {
    @Test func trimmingKeepsExactMultilingualTurnsAndCanBeCancelled() async throws {
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture", contextLength: 4096)
        let budget = ContextBudget(model: model, purpose: .reply)
        let history = (0..<42).flatMap { index in
            [ModelMessage(role: .user, text: "第 \(index) 次 edit", sourceMessageID: UUID()),
             ModelMessage(role: .assistant, text: String(repeating: "尾声🌙 cafe\u{301}\n", count: 16), sourceMessageID: UUID())]
        }
        let input = ModelContext(applicationInstructions: ChatContextPreparation.applicationInstructions,
            history: history, currentMessage: .init(role: .user, text: "最后留下了哪一项？"))
        let protected = try #require(history[3].sourceMessageID)
        let lower = Set(history.enumerated().compactMap { $0.offset.isMultiple(of: 6) ? $0.element.sourceMessageID : nil })
        let required = ContextBlock(.reference, citation: "R1", label: "Selected", text: "Keep this excerpt.")
        var reference = input.including([required], localOnly: true, removalOrder: [])
            .prioritizing(citations: [], messages: [protected], lowerPriority: lower)
        while !budget.accommodates(reference) {
            reference = try #require(reference.discardingOldestOptionalContent())
        }
        @Sendable func fitted() throws -> ModelContext {
            try budget.fit(input, blocks: [required], scores: [:], messages: [protected], lowerPriority: lower)
        }
        let actual = try fitted()
        #expect(actual.history.map(\.sourceMessageID) == reference.history.map(\.sourceMessageID))
        #expect(actual.history.contains { $0.sourceMessageID == protected })
        let expected = try reference.reviewableText()
        #expect(try actual.reviewableText() == expected)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try fitted()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
