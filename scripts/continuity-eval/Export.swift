// Copied only into the requested isolated checkout during an opt-in run.
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

// INCLUDE FITTED INPUT
// INCLUDE TURN TRACE

struct OfflineContinuityExport {
    struct Row: Decodable {
        let id: String
        let turns: [[String]]
        let ask: String
        let peer: Bool?
        #if __FITTED_HISTORY__
        let edits: [Edit]?
        #endif
    }
    struct Source: Encodable {
        let offset: Int
        let role: String
        let position: String
        let truncated: Bool
    }
    private struct Sample: Encodable {
        let id: String
        let window: String
        let text: String
        let sources: [Source]
        let omitted: [String]
        let bytes: Int
        let reviewBytes: Int
        let trims: Int
        let extraCalls: Int
        let assemblyMS: Int
        var fittedInput: FittedInput?
        #if __FITTED_HISTORY__
        var historyAudit: HistoryAudit?
        #endif
    }

    #if __FITTED_HISTORY__
    struct Edit: Decodable, Sendable {
        enum Action: String, Decodable, Sendable { case pause, resume, exclude, restore, confirm, forget }
        let action: Action
        let after: Int
        let turn: Int?

        func apply(to state: inout ServerState, chat: UUID, device: UUID) throws {
            let settings = state.memorySettings
            let change: MemoryChange
            if action == .pause || action == .resume {
                change = .automatic(.chat(chat), action == .resume)
            } else {
                let number = try #require(turn)
                let thread = try #require(state.app.chats.first { $0.id == chat })
                let users = thread.messages.filter { $0.role == .user }
                try #require(number > 0 && number <= users.count && users.count == after)
                let origin = users[number - 1].id
                if action == .exclude || action == .restore {
                    change = .exclude(origin, action == .exclude)
                } else {
                    let matches = settings.notes.filter { $0.source == origin }
                    try #require(matches.count == 1)
                    var item = matches[0]
                    if action == .confirm {
                        try #require(item.status == .candidate && item.automatic)
                        item.status = .confirmed
                        change = .save(item)
                    } else {
                        change = .forget(item.id)
                    }
                }
            }
            try state.editMemory(.init(settings.revision, change), device: device)
        }
    }

    // Durable provenance and controls immediately before the final reply.
    // No source text, workspace UUIDs or evaluator answers are added here.
    private struct HistoryAudit: Encodable {
        struct Copy: Encodable { let reply: Int; let parents: [Int] }
        let copies: [Copy]
        let paused: Bool
        let excluded, forgotten, candidates, confirmed: [Int]

        init(state: ServerState, chat: UUID, messages: [Message]) throws {
            let settings = state.memorySettings
            let offsets = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
            func positions(_ ids: [UUID]) -> [Int] { ids.compactMap { offsets[$0] }.sorted() }
            paused = settings.disabled.contains(.chat(chat))
            excluded = positions(Array(settings.excluded ?? []))
            forgotten = positions(Array(state.context.forgotten.keys))
            candidates = positions(settings.notes.compactMap { $0.status == .candidate ? $0.source : nil })
            confirmed = positions(settings.notes.compactMap { $0.status == .confirmed ? $0.source : nil })
            copies = try messages.enumerated().compactMap { index, item in
                guard item.role == .assistant, let parents = state.context.requests[item.id]?.echoOrigins else { return nil }
                let locations = positions(parents)
                try #require(locations.count == parents.count)
                return Copy(reply: index, parents: locations)
            }
        }
    }
    #endif

    @Test func exportSyntheticContextOnly() async throws {
        let directory = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__)
        let cases = try JSONDecoder().decode([Row].self, from: Data(contentsOf: directory.appending(path: "input.json")))
        let initialWindow: Int? = __INITIAL_WINDOW__
        #if __TURN_TRACE__
        var samples = [TurnTrace]()
        #else
        let captureInput = __CAPTURE_INPUT__
        var samples = [Sample]()
        #endif
        for row in cases {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let store = f.service.store
            // Pin the requested host budget before the first turn. Admission,
            // history eligibility and validation all use the same model.
            let model: ModelProfile
            if let initialWindow {
                model = try await store.update { state in
                    let i = try #require(state.app.models.firstIndex { $0.id == f.model.id })
                    state.app.models[i].contextLength = initialWindow
                    state.revise()
                    return state.app.models[i]
                }
            } else { model = f.model }
            let registry = ComponentRegistry(workspace: f.service.host.directory)
            #if __FITTED_HISTORY__
            try #require(model.kind == .mock && model.model == "context-fixture")
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                     exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: f.service.localModels, client: client)
            #endif
            for (i, pair) in (row.turns + [[row.ask]]).enumerated() {
                #if __FITTED_HISTORY__
                for edit in row.edits ?? [] where edit.after == i {
                    try await store.update { state in
                        try edit.apply(to: &state, chat: f.chat.id, device: f.peer)
                    }
                }
                #endif
                let final = i == row.turns.count
                let file = pair.count == 3 ? ChatFileAttachment(name: "note.txt", text: pair[2]) : nil
                let input = NewMessage(text: pair[0], modelID: model.id, approveCloud: false,
                    cloudPreferenceRevision: nil, computerObservation: nil, attachments: file.map { [$0] },
                    toolkitResourceID: nil, toolkitMailAccountID: nil)
                _ = try await f.service.message(in: f.chat.id, input: input,
                    deviceID: final && row.peer == true ? f.peer : f.owner)
                let claim = try #require(try await store.claimQueuedReply())
                let state = await store.snapshot()
                let pin = try #require(state.context.requests[claim.run.id])
                let start = Date()
                let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
                var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                                   model: model, registry: registry, base: base)
                // SYNTHETIC SELECTION TRACE
                let fitted = try session.plan(.reply, model: model)
                let policy = DispatchPolicy(claim: claim, model: model, plan: fitted, registry: registry)
                try policy.validate(state)
                if final {
                    try policy.validateMaterial(state)
                    let hostMS = Date().timeIntervalSince(start) * 1000
                    let messages = state.app.chats[0].messages
                    #if __TURN_TRACE__
                    let count = row.turns.count * 2
                    try #require(messages.indices.contains(count) && messages[count].id == pin.origin)
                    let offsets = Dictionary(uniqueKeysWithValues: messages.prefix(count).enumerated().map { ($1.id, $0) })
                    var frames = [try TurnTrace.Frame(fitted, offsets: offsets, transcript: messages)]
                    #else
                    var captures = [(Int, ContextPlan, ModelProfile, Double)]()
                    #endif
                    for window in ["normal", "small"] {
                        var plan = fitted
                        var trims = 0
                        var profile = model
                        var refitMS = 0.0
                        if window == "small" {
                            // Use the application's template overflow path, never splice the rendered text.
                            let refit = Date()
                            profile.contextLength = 4096
                            let budget = ContextBudget(model: profile, purpose: .reply)
                            while !budget.accommodates(plan.input) {
                                try #require(try plan.trimOptional())
                                #if __TURN_TRACE__
                                frames.append(try TurnTrace.Frame(plan, offsets: offsets, transcript: messages))
                                #endif
                                trims += 1
                            }
                            refitMS = Date().timeIntervalSince(refit) * 1000
                        }
                        try DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry).validate(state)
                        #if __TURN_TRACE__
                        if window == "small" {
                            try #require(frames.count == trims + 1)
                            let initial = FittedInput.Initial(session, policy: policy, state: state, transcript: messages)
                            samples.append(try TurnTrace(initial, frames: frames, model: model, small: profile,
                                history: session.history, policy: policy, pin: pin, state: state, offsets: offsets))
                        }
                        #else
                        func source(_ id: UUID?, _ text: String, _ position: String) -> Source {
                            guard let offset = messages.firstIndex(where: { $0.id == id }) else {
                                return Source(offset: -1, role: "other", position: position, truncated: false)
                            }
                            return Source(offset: offset, role: messages[offset].role.rawValue, position: position,
                                          truncated: messages[offset].text != text)
                        }
                        var sources = plan.input.history.map { source($0.sourceMessageID, $0.text, "recent") }
                        for cite in plan.trace.sources {
                            let block = try #require(plan.input.blocks.first { $0.citation == cite.id })
                            #if __FITTED_HISTORY__
                            if cite.kind == .memory {
                                sources.append(Source(offset: -1, role: "memory",
                                    position: cite.id + " " + cite.label, truncated: false))
                                continue
                            }
                            #endif
                            sources.append(source(cite.location.id, block.text, cite.id + " " + cite.label))
                        }
                        let review = try plan.input.reviewableText()
                        #expect(try plan.input.inputBytes() == plan.trace.estimatedBytes)
                        if captureInput { captures.append((samples.count, plan, profile, refitMS)) }
                        samples.append(Sample(id: row.id, window: window, text: review, sources: sources,
                            omitted: plan.trace.omissions, bytes: plan.trace.estimatedBytes,
                            reviewBytes: review.utf8.count, trims: trims, extraCalls: plan.trace.calls - 1,
                            assemblyMS: Int(Date().timeIntervalSince(start) * 1000),
                            fittedInput: nil))
                        #endif
                    }
                    #if !__TURN_TRACE__
                    // Never charge the normal-window diagnostics to the small-window timer.
                    if captureInput {
                        let initial = FittedInput.Initial(session, policy: policy, state: state, transcript: messages)
                        for (index, plan, profile, refitMS) in captures {
                            samples[index].fittedInput = try FittedInput(plan, from: initial, model: profile,
                                hostMS: hostMS, refitMS: refitMS)
                        }
                    }
                    #if __FITTED_HISTORY__
                    let audit = try HistoryAudit(state: state, chat: f.chat.id, messages: messages)
                    for index in samples.indices.suffix(2) { samples[index].historyAudit = audit }
                    #endif
                    #endif
                }
                // Only the provider response is synthetic. Commit the fixed transcript,
                // never the observer's answer, so subsequent inputs stay comparable.
                #if __FITTED_HISTORY__
                let dispatched = try await gateway.invoke(policy)
                let result = CallResult(id: dispatched.id, output: .init(text: final ? "End" : pair[1],
                    inputTokens: dispatched.output.inputTokens, outputTokens: dispatched.output.outputTokens))
                try await store.update { current in
                    try policy.validate(current, verifyFiles: false)
                    try current.completeReply(claim, model: model, result: result, trace: fitted.trace,
                                              history: fitted.input.history)
                }
                #else
                let result = CallResult(id: UUID(), output: .init(text: final ? "End" : pair[1],
                                                                   inputTokens: nil, outputTokens: nil))
                try await store.update { current in
                    try policy.validate(current, verifyFiles: false)
                    try current.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
                    current.context.calls[result.id]?.dispatchedAt = .now
                    try current.completeReply(claim, model: model, result: result, trace: fitted.trace)
                }
                #endif
            }
        }
        try JSONEncoder().encode(samples).write(to: directory.appending(path: "samples.json"), options: .atomic)
    }
}
