// Installed exclusively by the opt-in driver in a synthetic, isolated test root.
import AidesCore
import AidesExecution
import Darwin
import Foundation
import FoundationModels
import Testing
import Vapor
@testable import AidesServer

// The normal test launcher belongs to Xcode. MLXRuntime requires mlx.metallib
// next to the executable, so run the same filtered test with a private launcher.
private struct MLXExperiment {
    struct Options: Decodable {
        let directory: String
        let revision: String
        let window: Int
    }

    let catalog: URL
    let artifact: LocalModelArtifact
    let window: Int

    static func relaunchIfNeeded(in root: URL) throws -> Bool {
        let executable = try #require(Bundle.main.executableURL).resolvingSymlinksInPath()
        let helper = root.appending(path: "swiftpm-testing-helper")
        if executable.path == helper.path { return false }
        guard executable.lastPathComponent == helper.lastPathComponent,
              CommandLine.arguments.contains("--test-bundle-path"),
              CommandLine.arguments.contains(where: { $0.contains("OfflinePlanningProbe") })
        else { throw StorageError("MLX planning requires the filtered macOS SwiftPM testing helper.") }
        try FileManager.default.copyItem(at: executable, to: helper)
        let process = Process()
        process.executableURL = helper
        process.arguments = Array(CommandLine.arguments.dropFirst())
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw StorageError("The private MLX test runner failed.")
        }
        return true
    }

    // Foundation may shorten /private/var to /var even after resolving
    // symlinks. Canonicalize directories only, never the pinned leaf.
    private static func physicalDirectory(_ directory: URL) throws -> String {
        guard let path = realpath(directory.path, nil) else {
            throw StorageError("Cannot resolve the MLX snapshot directory.")
        }
        defer { free(path) }
        return String(cString: path)
    }

    init(options: Options, root: URL) throws {
        let source = URL(fileURLWithPath: options.directory, isDirectory: true)
        let matching = LocalModelCatalog.artifacts.values.filter { $0.revision == options.revision }
        guard let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              capacity >= 4 * 1024 * 1024 * 1024 else {
            throw StorageError("Less than 4 GiB free for the private MLX snapshot.")
        }
        guard matching.count == 1, let item = matching.first,
              (512...item.variant.contextLength).contains(options.window),
              LocalModelDownload.isComplete(item, in: source) else {
            throw StorageError("Use a complete Aides model snapshot and a supported context length.")
        }
        window = options.window
        artifact = item
        // restoreProfiles() maintains installation state. Never point it at
        // the original cache. Clone only the pinned files, once per corpus.
        catalog = root.appending(path: "catalog", directoryHint: .isDirectory)
        let destination = catalog.appending(path: item.variant.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let origin = try Self.physicalDirectory(source)
        let target = try Self.physicalDirectory(destination)
        for name in item.files.map(\.name) + [".aides-ready"] {
            let from = origin + "/" + name
            let to = target + "/" + name
            guard clonefile(from, to, UInt32(CLONE_NOFOLLOW_ANY)) == 0 else {
                throw StorageError("A same-volume APFS clone is required (errno \(errno)). No copy fallback.")
            }
        }
        guard LocalModelDownload.isComplete(item, in: destination) else {
            throw StorageError("The private model snapshot is incomplete.")
        }
        try LocalModelDownload.verifyReviewer(item, in: destination)
    }

    func gateway(_ f: OperationFixture) async throws -> (ModelProfile, ModelGateway) {
        let store = f.service.store
        let variant = artifact.variant
        let profile = ModelProfile(id: f.model.id, name: artifact.modelName, kind: .mlx, endpoint: "",
            model: variant.id, supportsVision: variant.acceptsImages, contextLength: window)
        try await store.update { state in
            state.app.models = [profile]
            state.revise()
        }
        let local = LocalModelLibrary(directory: catalog, store: store, artifacts: [variant.id: artifact],
            transfer: { _, _, _, _ in throw StorageError("The planning probe is offline.") })
        try await local.restoreProfiles()
        let state = await store.snapshot()
        let model = try #require(state.app.models.first { $0.id == profile.id && $0.canRun })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local, client: ModelClient())
        return (model, gateway)
    }

    // Replay only the input corpus. Seed turns need the exact same frozen
    // target and window as the question. They never invoke the local model.
    func seed(_ pair: [String], file: ChatFileAttachment?, chat: ContinuityConversation,
              model: ModelProfile) async throws {
        let claim = try await chat.submit(pair[0], file: file)
        let store = chat.service.store
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        var turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: model,
                                         registry: chat.registry, base: base)
        let plan = try turn.plan(.reply, model: model)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
        let result = CallResult(id: UUID(), output: .init(text: pair[1], inputTokens: nil, outputTokens: nil))
        try await store.update { live in
            try policy.validate(live)
            try policy.validateMaterial(live)
            try live.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            live.context.calls[result.id]?.dispatchedAt = .now
            try live.completeReply(claim, model: model, result: result, trace: plan.trace)
        }
    }
}

struct OfflinePlanningProbe {
    struct Row: Decodable, Sendable {
        let id: String
        let ask: String
        let turns: [[String]]
        let rule: String?
        let selected: Bool?
        let manual: Bool?
        let accounts: [String]?
        let binding: String?
        let supplement: String?
        let secondList: Bool?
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
    }
    struct Inference: Encodable {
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
        var steps = [Step]()
        var reply = ""
        var delivered = [ResultRow]()
        var reads = 0
        var calls = 0
        var revisions = [Int]()
        var unavailable: String?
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
        let skill = "---\nname: sampling\ndescription: Sampling procedure.\n---\n" +
            "Check the current ledger selection and scope. Do not change any records. Respect the current user's exclusions.\n" +
            (row.rule ?? "No size specified. Ask first.")
        var files = [
            "component.json": Data(manifest.utf8), "connector/ledger.json": Data(definition.utf8),
            "skills/sampling/SKILL.md": Data(skill.utf8)]
        if let text = row.supplement {
            files["skills/sampling/references/details.md"] = Data(text.utf8)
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
                    "operations":.array(lists.map { .string($0) })])
            }
            var id: UUID?
            if row.rule != nil {
                var method = ComponentBinding(area: area, component: package.storageKey, kind: .skill, entry: "sampling")
                method.manual = row.manual ?? false
                try state.bind(method)
                id = method.id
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

    private func exercise(_ row: Row, script: [CJ]?, mlx: MLXExperiment?) async throws -> Sample {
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
        if row.selected == true || row.binding != nil {
            var chosen = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
            chosen.modelID = model.id
            if row.selected == true {
                guard let id else { throw StorageError("Missing synthetic skill.") }
                chosen.skill = id
            }
            if let target = row.binding {
                let state = await store.snapshot()
                let binding = try #require(state.bindings?.first {
                    state.components.settings[$0.id]?["name"] == .string(target + " ledger")
                })
                chosen.approved = [binding.id]
                chosen.lookup = true
            }
            selection = chosen
        }
        let claim: ClaimedReply
        do {
            claim = try await chat.submit(row.ask, peer: true, selection: selection)
        } catch let error as AbortError where error.status == .badRequest {
            // A rejected submission has no planning step or delivered reply.
            // Preserve its actual reason and continue the independent corpus.
            return Sample(id:row.id,admissionError:"400 " + error.reason)
        }
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var loop = AgentLoop()
        var sample = Sample(id: row.id)
        func account(_ binding: UUID) -> String? {
            let name = state.components.settings[binding]?["name"]?.text
            return (row.accounts ?? ["Maple"]).first { $0 + " ledger" == name }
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
            return step
        }
        while case let .lookup(deadline) = loop.next(eligible: turn.needsLookup, consumed: turn.calls,
            reads: turn.reads, now: .now, deadline: turn.deadline) {
            var plan: ContextPlan
            do { plan = try turn.plan(.lookup, model: model) }
            catch ModelExecutionError.inputLimit where mlx != nil {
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
                    for (name, handle) in step.visible {
                        output = output.replacingOccurrences(of: "\"@" + name + "\"",with:"\"" + handle + "\"")
                    }
                    step.output = output
                } else if let gateway = route?.1 {
                    let runner = TurnPreparation(claim: claim, gateway: gateway, registry: chat.registry,
                                                 clock: LookupClock(), useLoop: true)
                    let began = ContinuousClock.now
                    var timing = Inference(remainingMS: milliseconds(began.duration(to: deadline)))
                    defer {
                        timing.callMS = milliseconds(began.duration(to: .now))
                        step.mlx = timing
                    }
                    // Real MLX template and handoff. Only a pre-dispatch
                    // overflow can refit the same plan under the same clock.
                    while true {
                        try policy.checkDeadline()
                        do {
                            let result = try await runner.lookup(policy, deadline: deadline)
                            try await gateway.account(result, owner: claim.owner)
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
                    let prior = turn.reads
                    try await turn.fallback(latest:latest)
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
            }
            step.reads = turn.reads
            sample.steps.append(step)
            if !step.accepted { break }
        }
        let end = await latest()
        sample.calls = mlx == nil ? turn.calls : end.consumedLookups(for: claim.run.id)
        sample.reads = turn.reads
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
        if FileManager.default.fileExists(atPath: configuration.path) {
            try #require(!FileManager.default.fileExists(atPath: root.appending(path:"script.json").path))
            if try MLXExperiment.relaunchIfNeeded(in: root) { return }
            let options = try JSONDecoder().decode(MLXExperiment.Options.self, from: Data(contentsOf: configuration))
            mlx = try MLXExperiment(options: options, root: root)
        } else { mlx = nil }
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: root.appending(path:"input.json")))
        let commands = root.appending(path:"script.json")
        let script = try FileManager.default.fileExists(atPath: commands.path) ?
            JSONDecoder().decode([String:[CJ]].self, from: Data(contentsOf: commands)) : nil
        var samples = [Sample]()
        for row in rows {
            if let script { try #require(script[row.id] != nil) }
            let sample: Sample
            do {
                sample = try await exercise(row, script: script?[row.id], mlx: mlx)
            } catch ModelExecutionError.inputLimit where mlx != nil {
                sample = Sample(id: row.id, unavailable: "assemblyInputLimit")
            }
            print("plan \(row.id) \(sample.steps.map(\.status))")
            samples.append(sample)
        }
        try JSONEncoder().encode(samples).write(to: root.appending(path:"samples.json"), options: .atomic)
    }
}
