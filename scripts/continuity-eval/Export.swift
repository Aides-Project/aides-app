// Copied only into the requested isolated checkout during an opt-in run.
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

// INCLUDE FITTED INPUT

struct OfflineContinuityExport {
    struct Row: Decodable {
        let id: String
        let turns: [[String]]
        let ask: String
        let peer: Bool?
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
    }

    @Test func exportSyntheticContextOnly() async throws {
        let directory = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__)
        let cases = try JSONDecoder().decode([Row].self, from: Data(contentsOf: directory.appending(path: "input.json")))
        let captureInput = __CAPTURE_INPUT__
        let initialWindow: Int? = __INITIAL_WINDOW__
        var samples = [Sample]()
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
            for (i, pair) in (row.turns + [[row.ask]]).enumerated() {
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
                let fitted = try session.plan(.reply, model: model)
                let policy = DispatchPolicy(claim: claim, model: model, plan: fitted, registry: registry)
                try policy.validate(state)
                if final {
                    try policy.validateMaterial(state)
                    let hostMS = Date().timeIntervalSince(start) * 1000
                    let messages = state.app.chats[0].messages
                    var captures = [(Int, ContextPlan, ModelProfile, Double)]()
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
                                trims += 1
                            }
                            refitMS = Date().timeIntervalSince(refit) * 1000
                        }
                        try DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry).validate(state)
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
                    }
                    // Never charge the normal-window diagnostics to the small-window timer.
                    if captureInput {
                        let initial = FittedInput.Initial(session, policy: policy, transcript: messages)
                        for (index, plan, profile, refitMS) in captures {
                            samples[index].fittedInput = try FittedInput(plan, from: initial, model: profile,
                                hostMS: hostMS, refitMS: refitMS)
                        }
                    }
                }
                // Only the provider response is synthetic. Commit the fixed transcript,
                // never the observer's answer, so subsequent inputs stay comparable.
                let result = CallResult(id: UUID(), output: .init(text: final ? "End" : pair[1],
                                                                   inputTokens: nil, outputTokens: nil))
                try await store.update { current in
                    try policy.validate(current, verifyFiles: false)
                    try current.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
                    current.context.calls[result.id]?.dispatchedAt = .now
                    try current.completeReply(claim, model: model, result: result, trace: fitted.trace)
                }
            }
        }
        try JSONEncoder().encode(samples).write(to: directory.appending(path: "samples.json"), options: .atomic)
    }
}
