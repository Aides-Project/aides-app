// Installed exclusively by the opt-in driver in a synthetic, isolated test root.
import AidesCore
@testable import AidesExecution
import Darwin
import Foundation
import FoundationModels
import Testing
import Vapor
@testable import AidesServer

// INCLUDE MLX FIXTURE

private extension ModelGateway {
    // The test transport reserves its dispatch before rendering the template.
    // Recheck after fitting too. A spent call cannot be retried on overflow.
    func greedyLookup(_ policy: DispatchPolicy) -> ModelGateway {
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { original, location, emit in
                guard policy.plan.purpose == .lookup, original.provider == .mlx,
                      original.requiresCompleteOutput, original.localCanvasHeader == nil,
                      original.localDraft == nil else { throw ModelExecutionError.invalidConfiguration }
                let request = ModelRequest(provider: .mlx, endpoint: original.endpoint, model: original.model,
                    context: original.context, maxOutputTokens: original.maxOutputTokens, localModel: location,
                    requiresCompleteOutput: true, greedyLocalDecoding: true,
                    prefersDirectLocalResponse: original.prefersDirectLocalResponse)
                try request.validate()
                return try await MLXRuntime.shared.generate(request, local: location, beforeInference: {
                    try await policy.verifyLiveWorkspaceSources(host: self.host, store: self.store)
                    let current = await self.store.snapshot()
                    try policy.validate(current)
                    try policy.validateMaterial(current)
                    try policy.checkDeadline()
                }, onText: emit)
            })
        return ModelGateway(host: host, store: store, chatGPT: chatGPT, localModels: localModels, client: client)
    }
}

// INCLUDE MLX REPLAY

struct OfflinePlanningProbe {
    private struct Sampling: Decodable { let greedy: Bool }
    struct Method: Decodable, Sendable {
        let id, name, description, rule: String
        let manual, enabled: Bool?
        let supplement: String?
    }
    struct Row: Decodable, Sendable {
        let id: String
        let ask: String
        let turns: [[String]]
        let rule: String?
        let selected: Bool?
        let manual: Bool?
        let accounts: [String]?
        let binding: String?
        let lookup: Bool?
        let supplement: String?
        let secondList: Bool?
        let skills: [Method]?
        let selectedSkill: String?
        let grants: [String:[String]]?
    }
    struct Step: Encodable {
        var input: String
        var bytes: Int
        var output = ""
        var status = "started"
        var parsed = false
        var accepted = false
        var reads = 0
        var fallbackReads: Int?
        var verified = 0
        var elapsedMS = 0
        var mlx: Inference?
        var loaded = false
        var visible = [String:String]()
        var receipts = [ResultRow]()
        // Only the optional multi-method corpus asks for an audit trail.
        var methods: [String:String]?
        var guidanceBefore: [String]?
        var guidanceAfter: [String]?
        var confirmed: [Page]?
    }
    struct Page: Encodable {
        let account, list: String
        let limit: Int
    }
    struct Inference: Encodable {
        let greedy: Bool
        var callMS = 0
        var remainingMS = 0
        var refits = 0
        var dispatched = false
        var received = false
        var inputTokens: Int?
        var outputTokens: Int?
    }
    struct ResultRow: Encodable {
        let account: String
        let text: String
    }
    struct Sample: Encodable {
        let id: String
        var admissionError: String?
        var initiallyEligible: Bool?
        var preflight = [String]()
        var lookup: Bool?
        var hostStop: String?
        var steps = [Step]()
        var reply = ""
        var delivered = [ResultRow]()
        var reads = 0
        var calls = 0
        var revisions = [Int]()
        var unavailable: String?
        var initialGuidance: [String]?
        var finalGuidance: [String]?
        var ending: String?
    }

    private func milliseconds(_ duration: Duration) -> Int {
        let time = duration.components
        return max(0, Int(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000))
    }

    func prepare(_ row: Row, in f: OperationFixture) async throws -> UUID? {
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        let accounts = row.accounts ?? ["Maple"]
        try #require((1...100).contains(accounts.count) && Set(accounts).count == accounts.count)
        let manifest = #"""
        {"id":"samples","name":"Samples","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"ledger","name":"Ledger","entry":"connector/ledger.json"}],
         "skills":[{"id":"sampling","name":"Sampling guide","description":"Determine the sample size for ledger checks.","entry":"skills/sampling/SKILL.md","requires":["connector:ledger"]}]}
        """#
        let lists = row.secondList == true ? ["samples", "cards"] : ["samples"]
        let collections = lists.map { $0 == "samples" ? "rows" : $0 }
        let schemas = collections.map { #"{"id":"\#($0)","schema":{"type":"object"}}"# }.joined(separator: ",")
        let operations = zip(lists, collections).map { operation, collection in
            #"""
         {"id":"\#(operation)","name":"Inspect \#(operation)","input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"],"additionalProperties":false},
         "output":{"type":"object"},"effects":["read"],"availability":["agent"],
         "execution":{"adapter":"storage","action":"list","collection":"\#(collection)"}}
         """#
        }.joined(separator: ",")
        let definition = #"""
        {"datasets":[{"id":"local","name":"Ledger","version":1,"collections":[\#(schemas)]}],
         "operations":[\#(operations)]}
        """#
        let methods = row.skills ?? [Method(id: "sampling", name: "Sampling guide",
            description: "Determine the sample size for ledger checks.", rule: row.rule ?? "No size specified. Ask first.",
            manual: row.manual, enabled: true, supplement: row.supplement)]
        var files = ["component.json": Data(manifest.utf8), "connector/ledger.json": Data(definition.utf8)]
        if row.skills != nil {
            guard (2...3).contains(methods.count), Set(methods.map(\.id)).count == methods.count,
                  methods.allSatisfy({ $0.id.wholeMatch(of: /[a-z][a-z0-9-]{0,30}/) != nil }) else {
                throw StorageError("Invalid synthetic methods.")
            }
            let decoded = try JSONDecoder().decode(CJ.self, from: Data(manifest.utf8))
            var fields = try #require(decoded.objectValue)
            fields["skills"] = .array(methods.map { method in
                .object(["id": .string(method.id), "name": .string(method.name),
                         "description": .string(method.description), "entry": .string("skills/\(method.id)/SKILL.md"),
                         "requires": .array([.string("connector:ledger")])])
            })
            files["component.json"] = try JSONEncoder.sortedComponent(.object(fields))
        }
        for method in methods {
            let skill = "---\nname: \(method.id)\ndescription: Sampling procedure.\n---\n" +
                "Check the current ledger selection and scope. Do not change any records. Respect the current user's exclusions.\n" +
                method.rule
            files["skills/\(method.id)/SKILL.md"] = Data(skill.utf8)
            if let text = method.supplement {
                files["skills/\(method.id)/references/details.md"] = Data(text.utf8)
            }
        }
        let archive = LocalImport(source: "synthetic", files: files)
        return try await f.service.store.update { state in
            state.contextRevision = 0
            try registry.install(archive, state: &state)
            let package = try #require(state.installed?.values.first { $0.manifest.id == "samples" })
            state.components.areaMembers = [area:[package.storageKey]]
            for account in accounts {
                let binding = ComponentBinding(area: area, component: package.storageKey, kind: .connector, entry: "ledger")
                let schema = try #require(package.definition(binding)?["datasets"]?.list.first)
                var data = ComponentDataset(area: area, name: account, definition: schema, manager: package.installation)
                data.records["rows"] = (1...9).map { .object(["id":.string("sample-\(account)-\($0)")]) }
                if row.secondList == true {
                    data.records["cards"] = (1...9).map { .object(["id":.string("card-\(account)-\($0)")]) }
                }
                state.components.datasets[data.id] = data
                try state.bind(binding)
                state.components.settings[binding.id] = .object(["dataset":.id(data.id), "name":.string(account + " ledger"),
                    "operations":.array((row.grants?[account] ?? lists).map { .string($0) })])
            }
            var id: UUID?
            for entry in methods where row.skills != nil || row.rule != nil {
                var method = ComponentBinding(area: area, component: package.storageKey, kind: .skill, entry: entry.id)
                method.manual = entry.manual ?? false
                method.enabled = entry.enabled ?? true
                try state.bind(method)
                if row.skills == nil || entry.id == row.selectedSkill { id = method.id }
            }
            state.revise()
            return id
        }
    }

    @available(macOS 27.0, *)
    private func generate(_ text: String, until deadline: ContinuousClock.Instant) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let session = LanguageModelSession(model: .default)
                let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: ContextPurpose.lookup.outputLimit)
                return try await session.respond(to: text, options: options).content
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw LookupTimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? ""
        }
    }

    private func exercise(_ row: Row, script: [CJ]?, mlx: MLXExperiment?, greedy: Bool) async throws -> Sample {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let id = try await prepare(row, in: f)
        let store = f.service.store
        let chat = ContinuityConversation(fixture: f)
        let route = try await mlx?.gateway(f)
        let model = route?.0 ?? f.model
        for pair in row.turns {
            let file = pair.count == 3 ? ChatFileAttachment(name: "temporary.txt", text: pair[2]) : nil
            if let mlx { try await mlx.seed(pair, file: file, chat: chat, model: model) }
            else { try await chat.reply(pair[0], file: file, answer: pair[1]) }
        }
        var selection: TurnSelection?
        let selecting = row.selected == true || row.selectedSkill != nil
        if selecting || row.binding != nil || row.lookup != nil {
            var chosen = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
            chosen.modelID = model.id
            if selecting {
                guard let id else { throw StorageError("Missing synthetic skill.") }
                chosen.skill = id
            }
            if let target = row.binding {
                let state = await store.snapshot()
                let binding = try #require(state.bindings?.first {
                    state.components.settings[$0.id]?["name"] == .string(target + " ledger")
                })
                chosen.approved = [binding.id]
            }
            // The field represents the synthetic client control. A legacy
            // explicitly bound account also selected lookup in this driver.
            chosen.lookup = row.lookup ?? (row.binding != nil)
            selection = chosen
        }
        let claim: ClaimedReply
        do {
            claim = try await chat.submit(row.ask, peer: true, selection: selection)
        } catch let error as AbortError where error.status == .badRequest {
            // A rejected submission has no planning step or delivered reply.
            // Preserve its actual reason and continue the independent corpus.
            return Sample(id:row.id,admissionError:"400 " + error.reason, lookup: selection?.lookup == true)
        }
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var loop = AgentLoop()
        var sample = Sample(id: row.id, lookup: pin.selection?.lookup == true)
        func account(_ binding: UUID) -> String? {
            let name = state.components.settings[binding]?["name"]?.text
            return (row.accounts ?? ["Maple"]).first { $0 + " ledger" == name }
        }
        func guidance(_ source: AidesCore.SourceLocation) -> String? {
            guard let method = turn.catalog.skills.first(where: { $0.binding.id == source.id }) else { return nil }
            return method.binding.entry + (source.position.isEmpty ? "" : "/" + source.position)
        }
        func loadedGuidance() -> [String] {
            turn.items.compactMap { guidance($0.source) }
        }
        func describe(_ plan: ContextPlan) throws -> Step {
            var step = Step(input: try plan.input.reviewableText(), bytes: plan.trace.estimatedBytes)
            step.loaded = turn.items.contains { $0.kind == .skill }
            // A prior receipt may repeat an expired handle. Only the offers
            // on this step count. Retain the pre-offer layout for old exports.
            let menu = try plan.input.blocks.filter { $0.kind == .progress && $0.label.hasSuffix(" · catalog") }
                .map { block -> String in
                    let encoded = try JSONEncoder().encode(block)
                    let fields = try JSONSerialization.jsonObject(with:encoded) as? [String:Any]
                    if let offered = fields?["offers"] as? [[String:Any]] {
                        return offered.compactMap { $0["handle"] as? String }.joined(separator:"\n")
                    }
                    return block.text
                }.joined(separator:"\n")
            for operation in turn.catalog.operations {
                guard let name = account(operation.binding.id) else { continue }
                let pattern = #"\b"# + NSRegularExpression.escapedPattern(for:operation.handle) + #"-[0-9a-fA-F]{8}\b"#
                if let range = menu.range(of:pattern,options:.regularExpression) {
                    step.visible[operation.id == "cards" ? name + ".cards" : name] = String(menu[range])
                }
            }
            if row.skills != nil {
                // Count only offers surviving this request's actual fit. These
                // fresh claims never resume with an earlier attempt's handles.
                let offers = plan.input.blocks.filter { $0.kind == .progress && $0.label.hasSuffix(" · catalog") }
                    .flatMap { $0.offers ?? [] }
                var handles = [String:String]()
                for skill in turn.catalog.skills where offers.contains(where: {
                    $0.op == "load_skill" && $0.handle == skill.handle
                }) {
                    handles["skill:" + skill.binding.entry] = skill.handle
                }
                let references = offers.filter { $0.op == "read_resource" }
                if references.count == 1 { handles["appendix"] = references[0].handle }
                step.methods = handles
                step.guidanceBefore = loadedGuidance()
                step.confirmed = []
            }
            return step
        }
        if row.skills != nil { sample.initialGuidance = loadedGuidance() }
        sample.initiallyEligible = turn.needsLookup
        planning: while case let .lookup(deadline) = loop.next(eligible: turn.needsLookup, consumed: turn.calls,
            reads: turn.reads, now: .now, deadline: turn.deadline) {
            turn.recheckTarget(in: await latest())
            var plan: ContextPlan
            do {
                switch try turn.prepareLookup(model: model) {
                case .request(let proposal): sample.preflight.append("request"); plan = proposal
                case .denied:
                    sample.preflight.append("denied")
                    sample.hostStop = "denied"
                    break planning
                case .missingPrerequisite:
                    sample.preflight.append("missingPrerequisite")
                    sample.hostStop = "missingPrerequisite"
                    break planning
                }
            } catch ModelExecutionError.inputLimit where mlx != nil {
                sample.preflight.append("inputLimit")
                sample.unavailable = "lookupInputLimit"
                break
            }
            var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
            policy.lookupDeadline = deadline
            let prior = await latest()
            try policy.validate(prior)
            let start = ContinuousClock.now
            var step = try describe(plan)
            let before = Set(prior.components.receipts.keys)
            do {
                if let script {
                    // Only explicit scripted runs translate a display name to this attempt's handle.
                    let command = try #require(script.dropFirst(sample.steps.count).first)
                    var output = String(decoding: try JSONEncoder.sortedComponent(command), as: UTF8.self)
                    for (name, handle) in step.visible.merging(step.methods ?? [:], uniquingKeysWith: { a, _ in a }) {
                        output = output.replacingOccurrences(of: "\"@" + name + "\"",with:"\"" + handle + "\"")
                    }
                    step.output = output
                } else if let gateway = route?.1 {
                    let began = ContinuousClock.now
                    var timing = Inference(greedy: greedy, remainingMS: milliseconds(began.duration(to: deadline)))
                    defer {
                        timing.callMS = milliseconds(began.duration(to: .now))
                        step.mlx = timing
                    }
                    // Real MLX template and handoff. Only a pre-dispatch
                    // overflow can refit the same plan under the same clock.
                    while true {
                        try policy.checkDeadline()
                        do {
                            let runner = TurnPreparation(claim: claim, gateway: greedy ? gateway.greedyLookup(policy) : gateway,
                                registry: chat.registry, clock: LookupClock(), useLoop: true)
                            let result = try await runner.lookup(policy, deadline: deadline)
                            try await gateway.account(result, owner: claim.owner)
                            // MLX already drops reasoning events. Withhold literal markers too,
                            // without attempting to salvage JSON or rerun the model.
                            if result.output.text.range(of: #"(?i)</?(?:think|analysis|reasoning)>|<\|channel\|>analysis"#,
                                                        options: .regularExpression) != nil {
                                step.status = "reasoningDelimiter"
                                throw LookupFailure.invalidResponse
                            }
                            step.output = result.output.text
                            break
                        } catch MLXRuntimeError.contextExceeded {
                            let live = await latest()
                            guard live.consumedLookups(for: claim.run.id) == prior.consumedLookups(for: claim.run.id),
                                  try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                            timing.refits += 1
                            step = try describe(plan)
                            policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
                            policy.lookupDeadline = deadline
                            try policy.validate(live)
                        }
                    }
                } else if #available(macOS 27.0, *) {
                    guard case .available = SystemLanguageModel.default.availability else {
                        step.status = "unavailable"
                        sample.steps.append(step)
                        break
                    }
                    step.output = try await generate(step.input, until: deadline)
                } else { throw StorageError("The optional observer needs macOS 27.") }
                try policy.checkDeadline()
                try policy.validate(await latest())
                step.parsed = (try? Lookup.parse(step.output)) != nil
                step.status = step.parsed ? "invalidRequest" : "malformed"
                let observation = try await turn.evaluate(step.output, latest: latest)
                step.accepted = true
                step.verified = observation.verified
                step.status = observation.answer ? "answer" : String(describing: loop.observe(observation))
                if observation.answer { loop.finish() }
            } catch let error where error is LookupFailure || error is LookupTimedOut {
                if error is LookupTimedOut { step.status = "timeout" }
                // Mirror TurnPreparation's bounded recovery, keeping its
                // effects separate from the rejected model proposal.
                try policy.validate(await latest())
                if loop.beginFallback() {
                    turn.planningIncomplete = true
                    let prior = turn.reads
                    try await turn.fallback(after: error as? LookupFailure, latest: latest)
                    step.fallbackReads = turn.reads - prior
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if error is MLXRuntimeError || error is ModelExecutionError {
                    step.status = "modelError " + String(describing: error)
                } else if step.status == "started" {
                    step.status = "observerError " + String(describing: type(of: error))
                }
            }
            step.elapsedMS = milliseconds(start.duration(to: .now))
            let after = await latest()
            if step.mlx != nil {
                let calls = after.context.calls.filter { id, call in
                    prior.context.calls[id] == nil && call.taskID == claim.run.id &&
                    call.attemptID == claim.owner.attemptID && call.purpose == .lookup && call.modelID == model.id
                }
                try #require(calls.count <= 1)
                if let record = calls.values.first {
                    step.mlx?.dispatched = record.dispatchedAt != nil
                    step.mlx?.received = record.receivedAt != nil
                    step.mlx?.inputTokens = record.inputTokens
                    step.mlx?.outputTokens = record.outputTokens
                }
                if step.accepted {
                    try #require(step.mlx?.dispatched == true && step.mlx?.received == true)
                }
            }
            if row.skills != nil { step.guidanceAfter = loadedGuidance() }
            // A reply may echo a sample identifier from history. Count only
            // newly created host excerpts for this task and exact binding.
            for (id,receipt) in after.components.receipts where !before.contains(id) &&
                receipt["source"] == .string("agent") && receipt["task"]?.uuid == claim.run.id &&
                receipt["status"] == .string("excerpt") {
                let binding = try #require(receipt["binding"]?.uuid)
                let name = try #require(account(binding))
                let preview = try #require(receipt["preview"]?.text)
                try #require(receipt["resultDigest"]?.text == LocalImport.digest(Data(preview.utf8)))
                step.receipts.append(ResultRow(account:name,text:preview))
                // Join the real receipt to an accepted request by operation,
                // binding, attempt-local handle and the host's input digest.
                if row.skills != nil, step.accepted, let key = receipt["actionKey"]?.text {
                    for command in try Lookup.parse(step.output) where command.op == .read_operation {
                        guard let handle = command.handle, let limit = command.input?["limit"]?.intValue else { continue }
                        for op in turn.catalog.operations where op.binding.id == binding {
                            guard step.visible[op.id == "cards" ? name + ".cards" : name] == handle,
                                  try VerifiedEvidence.Read.key(command, target: op.location) == key else { continue }
                            step.confirmed?.append(Page(account: name, list: op.id, limit: limit))
                        }
                    }
                }
            }
            step.reads = turn.reads
            sample.steps.append(step)
            if !step.accepted { break }
        }
        let end = await latest()
        sample.calls = mlx == nil ? turn.calls : end.consumedLookups(for: claim.run.id)
        sample.reads = turn.reads
        if row.skills != nil {
            if let stop = sample.hostStop ?? sample.unavailable { sample.ending = stop }
            else if sample.steps.last?.status == "answer" { sample.ending = "answer" }
            else if let last = sample.steps.last, !last.accepted { sample.ending = "failed" }
            else if loop.finished { sample.ending = "hostFinished" }
            else if !LookupLimits.permitsCall(after: turn.calls) { sample.ending = "callLimit" }
            else if !LookupLimits.permitsRead(after: turn.reads) { sample.ending = "readLimit" }
            else if ContinuousClock.now >= turn.deadline { sample.ending = "deadline" }
            else { sample.ending = "ineligible" }
        }
        sample.revisions = end.components.datasets.values.map(\.revision).sorted()
        #expect(sample.revisions == state.components.datasets.values.map(\.revision).sorted())
        if sample.unavailable != nil { return sample }
        let final: ContextPlan
        do { final = try turn.plan(.reply, model: model) }
        catch ModelExecutionError.inputLimit where mlx != nil {
            sample.unavailable = "replyInputLimit"
            return sample
        }
        let delivery = DispatchPolicy(claim: claim, model: model, plan: final, registry: chat.registry)
        try delivery.validate(end)
        if mlx != nil { try delivery.validateMaterial(end) }
        sample.reply = try final.input.reviewableText()
        if row.skills != nil {
            sample.finalGuidance = final.trace.sources.compactMap { cite in
                guard final.input.blocks.contains(where: { $0.citation == cite.id }) else { return nil }
                return guidance(cite.location)
            }
        }
        for cite in final.trace.sources where cite.kind == .reference &&
            cite.location.position.hasPrefix("operation/") {
            let binding = try #require(account(cite.location.id))
            let block = try #require(final.input.blocks.first { $0.citation == cite.id })
            sample.delivered.append(.init(account:binding,text:block.text))
        }
        return sample
    }

    @Test func syntheticProtocolOnly() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        let configuration = root.appending(path: "mlx.json")
        let mlx: MLXExperiment?
        let greedy: Bool
        if FileManager.default.fileExists(atPath: configuration.path) {
            try #require(!FileManager.default.fileExists(atPath: root.appending(path:"script.json").path))
            if try MLXExperiment.relaunchIfNeeded(in: root, probe: "OfflinePlanningProbe", denyNetwork: true) { return }
            let data = try Data(contentsOf: configuration)
            let options = try JSONDecoder().decode(MLXExperiment.Options.self, from: data)
            greedy = try JSONDecoder().decode(Sampling.self, from: data).greedy
            mlx = try MLXExperiment(options: options, root: root)
        } else {
            mlx = nil
            greedy = false
        }
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: root.appending(path:"input.json")))
        let commands = root.appending(path:"script.json")
        let script = try FileManager.default.fileExists(atPath: commands.path) ?
            JSONDecoder().decode([String:[CJ]].self, from: Data(contentsOf: commands)) : nil
        var samples = [Sample]()
        for row in rows {
            if let script { try #require(script[row.id] != nil) }
            let sample: Sample
            do {
                sample = try await exercise(row, script: script?[row.id], mlx: mlx, greedy: greedy)
            } catch ModelExecutionError.inputLimit where mlx != nil {
                sample = Sample(id: row.id, unavailable: "assemblyInputLimit")
            }
            print("plan \(row.id) \(sample.steps.map(\.status))")
            samples.append(sample)
        }
        try JSONEncoder().encode(samples).write(to: root.appending(path:"samples.json"), options: .atomic)
    }
}
