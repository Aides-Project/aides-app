#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// One operator-supplied synthetic question. There is no model-visible test ID,
/// expected answer, selection hint, or user-controlled registry/tool definition.
struct ComponentInputTrial: Decodable, Sendable {
    typealias Fixture = RealComponentFixture
    typealias Page = Fixture.Page
    enum Skill: String, Decodable, Sendable { case tasks, noteguide }
    enum Timing: String, Decodable, Sendable { case admission, receipt }
    enum Table: String, Decodable, Sendable { case tasks, notes }
    struct Step: Decodable, Sendable {
        let table: Table
        let input: [String:CJ]
        var column: String?
    }
    let id: String
    let question: String
    let skill: Skill?
    let missing: Table?
    let correction: String?
    let correctionAt: Timing?
    let proposals: [Step]?
    var tables: [Table]?

    func check(cpu: Bool) throws {
        let properties = Set(["limit","offset","filter","where","sort","descending","revision","ids"])
        guard tables.map({ Set($0).count == $0.count }) ?? true,
              id.wholeMatch(of:/[a-zA-Z0-9_-]{1,64}/) != nil,
              (1...2048).contains(question.utf8.count), !question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              correction.map({ (1...1024).contains($0.utf8.count) && !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) ?? (correctionAt == nil),
              cpu == (proposals != nil), (proposals?.count ?? 0) <= 6,
              (proposals ?? []).allSatisfy({ step in
                  Set(step.input.keys).isSubset(of:properties) &&
                      (step.column.map { (1...64).contains($0.utf8.count) } ?? true)
              }) else {
            throw StorageError("Invalid component trial")
        }
    }

    struct Call: Encodable, Sendable {
        let purpose: String
        let menu: [String]
        let loadedSkills: [String]
        let skillMarkerLocations: [String:[String]]
        let pages: [Page]
        let receiptCount: Int
        let containsCorrection: Bool
        let originalQuestion: Bool
        var correctionAcceptedDuringCall = false
        var scriptedStep: Int?
        var choices = [String]()
        var outcome = "started"
    }

    struct Read: Encodable, Sendable {
        let table: String
        let page: Page
    }

    struct Report: Encodable, Sendable {
        let id: String
        let mode: String
        let skill: String?
        let missing: String?
        var measurements: ComponentCallMeter.Report?
        var selectedTables = [String]()
        var admitted = false
        var status = "not-started"
        var requests = [Call]()
        var receipts = [Read]()
        var observedCardRows = [[String]]()
        var events = [String]()
        var attempts = [String]()
        var correction = "none"
        var correctedAtCall: Int?
        var correctionReplayedOnce: Bool?
        var checkpointBefore: [String]?
        var checkpointAfter: [String]?
        var priorFit = "not-checked"
        var assistant = false
        var sameAnswerOnBothDevices = false
        var remainingReceiptsAtFinish = 0
        var titleOccurrences = [String:Int]()
        var skippedProposals = [Int]()
        var unusedProposals = 0
        var elapsedMs = 0
    }

    /// The only two source choices come from freshly installed packages. A missing
    /// table withdraws the real binding but preserves both the Skill and stored rows.
    func run(_ f: Fixture, model: ModelProfile, library: LocalModelLibrary,
             trace: ComponentListTrace? = nil,
             inference: ModelClient.LocalGenerate? = nil) async throws -> Report {
        try check(cpu:inference == nil)
        let start = ContinuousClock.now
        let tasks = try await f.install(.tasks)
        let notes = try await f.install(.notes)
        let sources = [tasks, notes]
        if let missing {
            let withdrawn = missing == .tasks ? tasks : notes
            try await f.manage("remove",["binding":.id(withdrawn.connector)])
        }
        var initial = Report(id:id,mode:inference == nil ? "cpu" : "autonomous",
                             skill:skill?.rawValue,missing:missing?.rawValue)
        initial.correction = correction == nil ? "none" : "not-reached"
        let state = await f.service.store.snapshot()
        // The historical trial fixture includes both installed synthetic
        // tables. Operators can choose a subset, including no connector.
        // Neither the question nor a scripted proposal determines a grant.
        let selected = Set((tables ?? [.tasks,.notes]).map(\.rawValue))
        let active = sources.filter { selected.contains($0.package.rawValue) && $0.package.rawValue != missing?.rawValue }
        initial.selectedTables = active.map { $0.package.rawValue }.sorted()
        var selection = TurnSelection(revision:state.contextRevision ?? 0)
        selection.modelID = model.id
        selection.approved = active.map(\.connector)
        if let skill { selection.skill = skill == .tasks ? tasks.skill : notes.skill }
        let input = NewMessage(text:question,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selection)
        do {
            _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.peer)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            initial.status = "admission-error"
            initial.elapsedMs = Int((start.duration(to:.now) / .milliseconds(1)).rounded())
            initial.unusedProposals = proposals?.count ?? 0
            return initial
        }
        let claim = try #require(try await f.service.store.claimQueuedReply())
        initial.admitted = true
        let frozen = await f.service.store.snapshot()
        let admitted = try Flagship.admittedLists(sources,claim:claim,in:frozen,registry:f.registry)
        let basis = try #require(frozen.context.requests[claim.run.id]?.basis)
        let observer = Receiver(trial:self,fixture:f,sources:sources,model:model,claim:claim,
                                admitted:admitted,basis:basis,report:initial,trace:trace)
        if correctionAt == .admission { try await observer.steer() }
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, location, onText in
                try await observer.generate(request,location:location,onText:onText,inference:inference)
            })
        let gateway = ModelGateway(host:f.service.host,store:f.service.store,chatGPT:f.service.chatGPT,
                                   localModels:library,client:client)
        let runtime = AgentRuntime(claim,gateway:gateway,notifications:f.service.jobs.notifications,
                                   registry:f.registry,clock:inference == nil ? LookupClock() : observer.meter.clock,
                                   useLoop:true)
        let status: WorkStatus
        if let trace, inference == nil {
            let bindings = Dictionary(uniqueKeysWithValues:sources.map { ($0.connector,$0.package.rawValue) })
            let task = claim.run.id
            status = await ListReadProbe.$observe.withValue({ id, event in
                if id == task { trace.observe(event,bindings:bindings) }
            }) { await runtime.run() }
        } else { status = await runtime.run() }
        return try await observer.finish(status,started:start)
    }

    actor Receiver {
        nonisolated let meter = ComponentCallMeter()
        let trial: ComponentInputTrial
        let fixture: Fixture
        let sources: [Fixture.Enabled]
        let model: ModelProfile
        let claim: ClaimedReply
        let admitted: [UUID:Fixture.Package]
        let basis: TaskBasis
        let trace: ComponentListTrace?
        var report: Report
        var seen = Set<UUID>()
        var next = 0

        init(trial: ComponentInputTrial, fixture: Fixture, sources: [Fixture.Enabled], model: ModelProfile,
             claim: ClaimedReply, admitted: [UUID:Fixture.Package], basis: TaskBasis,
             report: Report, trace: ComponentListTrace?) {
            self.trial = trial
            self.fixture = fixture
            self.sources = sources
            self.model = model
            self.claim = claim
            self.admitted = admitted
            self.basis = basis
            self.trace = trace
            self.report = report
        }

        func observe(_ state: ServerState) throws {
            let cards = (state.context.pendingChatCards[claim.run.id] ?? []).filter { card in
                sources.contains { $0.connector == card.source.id }
            }.map { $0.records.compactMap { $0?.id } }
            if cards.count > report.observedCardRows.count { report.observedCardRows = cards }
            for (key,row) in state.agentReceipts(claim.run.id) where seen.insert(key).inserted {
                guard let source = sources.first(where:{ $0.connector == row["binding"]?.uuid }),
                      row["status"] == .string("excerpt") else { throw StorageError("Unexpected component receipt") }
                let page = try AppJSON.decoder().decode(Page.self,from:Data(row.field("preview").utf8))
                // Selection is reported separately. Check the frozen list
                // and its live binding, even at finish after the run closed.
                guard admitted[source.connector] == source.package,
                      let binding = state.bindings?.first(where: { $0.id == source.connector }),
                      binding.enabled, binding.component == source.key,
                      state.componentsAllowed(binding), state.bindingInTime(binding.id),
                      basis.epoch(for: binding) == state.componentEpoch(binding),
                      let pack = state.installed?[source.key], basis.allows(binding, package: pack),
                      let settings = state.components.settings[source.connector],
                      settings["dataset"]?.uuid == source.dataset,
                      try state.agentGrant(binding, settings) == basis.operationGrants?[binding.id.uuidString],
                      state.components.datasets[source.dataset]?.revision == page.revision,
                      page.ids.isEmpty,
                      page.items.allSatisfy({ cell in
                          guard cell.objectValue?.count == 1, let pair = cell.objectValue?.first else { return false }
                          return source.package.records.contains { $0[pair.key] == pair.value }
                      }) else {
                    throw StorageError("Unexpected row identity")
                }
                report.receipts.append(Read(table:source.package.rawValue,page:page))
            }
        }

        // The other paired device uses the production steering endpoint. A replay
        // with the same request ID must have exactly one visible acknowledgement.
        func steer() async throws {
            guard let text = trial.correction, report.correction == "not-reached" else { return }
            report.correction = "attempted"
            report.correctedAtCall = report.requests.count
            let f = fixture, store = f.service.store, parent = claim
            let before = await store.snapshot()
            let other = before.chatState(for:f.owner)
            let run = try #require(other.tasks.first { $0.id == parent.run.id })
            let profile = try #require(other.models.first { $0.id == run.modelID })
            let route = try #require(ChatModelRoute(profile,in:other))
            let request = ChatFollowUpRequest(workspaceID:try #require(before.workspaceID),chatID:f.chat.id,
                taskID:run.id,originMessageID:parent.origin,attemptID:run.followUpAttemptID,requestID:UUID(),
                mode:.steer,text:text,expectedRoute:route,approveCloud:false)
            let accepted: AppState
            do {
                accepted = try await f.service.followUp(in:f.chat.id,input:request,deviceID:f.owner)
            } catch is CancellationError { throw CancellationError() }
            catch { report.correction = "rejected"; return }
            guard let ack = accepted.chatFollowUps.first(where:{ $0.taskID == run.id && $0.text == text && $0.mode == .steer })
            else { throw StorageError("Missing correction receipt") }
            report.correction = "accepted"
            let replay = try await f.service.followUp(in:f.chat.id,input:request,deviceID:f.owner)
            report.correctionReplayedOnce = replay.chatFollowUps.filter { $0.taskID == run.id && $0.text == text } == [ack]
            if trial.correctionAt != .admission {
                let after = await store.snapshot()
                do {
                    // This separate recovery check must not look like a live retry.
                    try await ListReadProbe.$observe.withValue(nil) {
                        try await self.verifyCheckpoint(before:before,after:after)
                    }
                }
                catch is CancellationError { throw CancellationError() }
                catch { report.priorFit = "verification-error" }
            }
        }

        // Re-evaluate only the captured read evidence against the two snapshots.
        // No model call or second tool proposal and no write to the running store.
        func verifyCheckpoint(before: ServerState, after: ServerState) async throws {
            let f = fixture, parent = claim
            let saved = try await f.service.store.inspect { _,tx in try TaskLedger(tx).checkpoint(parent) }
            guard let evidence = saved?.evidence, let pin = before.context.requests[parent.run.id] else {
                report.priorFit = "checkpoint-unavailable"
                return
            }
            // Recovery can normally reissue an argument-free read. Only replay
            // checkpoints for which every list result has its exact stored excerpt.
            let record = try evidence.checked(for:pin)
            let receipts = before.agentReceipts(parent.run.id).map(\.1)
            for read in record.operations where read.operation == .read_operation {
                guard receipts.contains(where:{ row in
                    row["actionKey"]?.text == read.fingerprint && row["status"] == .string("excerpt")
                        && row["binding"]?.uuid == read.target?.id && row["preview"]?.stringValue != nil
                }) else {
                    report.priorFit = "no-stored-excerpt"
                    return
                }
            }
            let base = try ChatContextPreparation.prepare(work:parent.run,model:model,snapshot:before)
            let seed = try await TurnSession(pin,latest:{ before },work:parent.run,model:model,registry:f.registry,
                base:base,recovering:true,componentStore:f.service.store,componentHost:f.service.host)
            var original = seed
            try await original.restore(evidence,latest:{ before })
            let fit = try original.plan(.reply,model:model)
            report.checkpointBefore = Page.from(fit.input.blocks).map { "rows:\($0.items.count)" }
            let updates = try original.syncSteering(in:after)
            if let scope = fit.fittedReads {
                do { try scope.validate(updates); report.priorFit = "still-valid" }
                catch is ApprovalExpired { report.priorFit = "invalidated" }
            } else { report.priorFit = "unfitted" }
            var recovered = seed
            try await recovered.restore(evidence,latest:{ after })
            report.checkpointAfter = Page.from(try recovered.plan(.reply,model:model).input.blocks).map { "rows:\($0.items.count)" }
        }

        func generate(_ request: ModelRequest, location: MLXModelLocation,
                      onText: @escaping @Sendable (String) async -> Void,
                      inference: ModelClient.LocalGenerate?) async throws -> ModelOutput {
            guard request.provider == .mlx, request.apiKey == nil, request.cloudMethod == nil else {
                throw ModelExecutionError.invalidConfiguration
            }
            try observe(await fixture.service.store.snapshot())
            let lookup = request.maxOutputTokens == ContextPurpose.lookup.outputLimit
            let reply = request.maxOutputTokens == ContextPurpose.reply.outputLimit
            let blocks = request.context.blocks
            let offers = blocks.flatMap { $0.offers ?? [] }
            // Planning can inline the Skill in a progress block. Match the same
            // pinned markers as the original worker and retain the block kinds.
            var markers = [String:[String]]()
            for item in sources {
                let marker = item.package == .tasks ? "Confirm the Area, source, account and list." :
                    "Ask which source, Area and account the user means."
                let matches = blocks.filter { $0.text.contains(marker) }.map { $0.kind.rawValue }
                if !matches.isEmpty { markers[item.package.skill] = matches }
            }
            let pages = Page.from(blocks)
            let index = report.requests.count
            trace?.record(.init(stage:lookup ? "lookup" : reply ? "reply" : "other",call:index+1,
                                tables:offers.compactMap { table($0) }))
            report.requests.append(Call(purpose:lookup ? "lookup" : reply ? "reply" : "other",
                menu:offers.map { $0.op + "/" + $0.name },loadedSkills:markers.keys.sorted(),
                skillMarkerLocations:markers,pages:pages,
                receiptCount:report.receipts.count,
                containsCorrection:trial.correction.map { request.context.userUpdates.contains($0) } ?? false,
                originalQuestion:request.context.currentMessage.text == trial.question))
            if report.correction == "not-reached", trial.correctionAt != .admission,
               !seen.isEmpty || !report.observedCardRows.isEmpty {
                try await steer()
                report.requests[index].correctionAcceptedDuringCall = report.correction == "accepted"
            }
            do {
                let output: ModelOutput
                if let inference {
                    output = try await meter.measure(request,location,onText,using:inference)
                } else if lookup && report.requests[index].correctionAcceptedDuringCall {
                    // This request was already assembled without the correction.
                    // Reserve the next scripted step for a fresh lookup, if any.
                    report.requests[index].outcome = "superseded-before-script"
                    return ModelOutput(text:#"{"action":"answer"}"#,inputTokens:12,outputTokens:1)
                } else if lookup {
                    let previous = next
                    output = try fixedProposal(offers)
                    if next != previous { report.requests[index].scriptedStep = next }
                } else {
                    let titles = pages.flatMap(\.items).compactMap { $0["title"]?.text }
                    output = ModelOutput(text:titles.isEmpty ? "No visible rows." : titles.joined(separator:", "),
                                         inputTokens:12,outputTokens:1)
                }
                if lookup { report.requests[index].choices = summarize(output.text,offers:offers) }
                report.requests[index].outcome = "returned"
                return output
            } catch {
                report.requests[index].outcome = ComponentCallMeter.classify(error)
                throw error
            }
        }

        // Both hard-pinned storage operations expose one local list per component.
        // Never infer an operation from the question, index an absent option, or
        // substitute the other table just because there is exactly one offer.
        func table(_ offer: ContextBlock.Offer) -> String? {
            guard offer.op == "read_operation" else { return nil }
            let matches = sources.filter { offer.name.hasPrefix($0.package.label + " · ") }
            return matches.count == 1 ? matches.first?.package.rawValue : nil
        }

        func fixedProposal(_ offers: [ContextBlock.Offer]) throws -> ModelOutput {
            let stop = ModelOutput(text:#"{"action":"answer"}"#,inputTokens:12,outputTokens:1)
            guard let steps = trial.proposals, next < steps.count else { return stop }
            let step = steps[next]
            next += 1
            let options = offers.filter { table($0) == step.table.rawValue }
            guard options.count == 1, let selected = options.first else {
                trace?.proposal(step,step:next,call:report.requests.count,trial:trial,matches:options.count)
                report.skippedProposals.append(next)
                return stop
            }
            let proposal = try Fixture.proposal(selected.handle,step.input,column:step.column)
            trace?.proposal(step,step:next,call:report.requests.count,trial:trial,matches:1)
            return ModelOutput(text:proposal,inputTokens:12,outputTokens:1)
        }

        func summarize(_ output: String, offers: [ContextBlock.Offer]) -> [String] {
            guard let commands = try? Lookup.parse(output) else { return ["invalid"] }
            if commands.isEmpty { return ["answer"] }
            return commands.map { command in
                var description = command.op.rawValue
                if let handle = command.handle {
                    if let match = offers.first(where:{ $0.handle == handle }) {
                        description += "/" + (table(match) ?? "offered")
                    } else { description += "/not-offered" }
                }
                for field in ["limit","offset"] {
                    if let n = command.input?[field]?.intValue { description += " " + field + "=" + String(n) }
                }
                for field in ["filter","ids","where","revision","sort","descending"] where command.input?[field] != nil {
                    description += " " + field
                }
                if command.column != nil { description += " column" }
                let titles = Set(sources.flatMap { $0.package.titles })
                if let title = command.input?["filter"]?["title"]?.text {
                    description += " title=" + (titles.contains(title) ? title : "other")
                }
                return description
            }
        }

        func finish(_ status: WorkStatus, started: ContinuousClock.Instant) async throws -> Report {
            let f = fixture
            let end = await f.service.store.snapshot()
            try observe(end)
            if trial.proposals == nil { report.measurements = meter.report(end,task:claim.run.id) }
            report.remainingReceiptsAtFinish = end.agentReceipts(claim.run.id).count
            let events = try await f.service.taskProgress(claim.run.id,after:0,deviceID:f.peer)
            report.events = events.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") }
            report.attempts = end.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
                .sorted { ($0.dispatchedAt ?? .distantPast) < ($1.dispatchedAt ?? .distantPast) }.map { $0.purpose.rawValue }
            func visible(_ device: UUID) -> String? {
                end.chatState(for:device).chats.first { $0.id == f.chat.id }?.messages.last { $0.role == .assistant }?.text
            }
            let answer = visible(f.peer)
            report.assistant = answer != nil
            report.sameAnswerOnBothDevices = answer != nil && answer == visible(f.owner)
            for title in Set(sources.flatMap({ $0.package.titles })) {
                report.titleOccurrences[title] = (answer ?? "").components(separatedBy:title).count - 1
            }
            report.status = String(describing:status)
            report.unusedProposals = (trial.proposals?.count ?? 0) - next
            report.elapsedMs = Int((started.duration(to:.now) / .milliseconds(1)).rounded())
            return report
        }
    }
}

extension ComponentInputTrial {
    func cpu(mirror: URL, trace: ComponentListTrace? = nil) async throws -> Report {
        try await Fixture.isolated(mirrorDirectory:mirror) { f in
            let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
            let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
            return try await run(f,model:model,library:library.library,trace:trace)
        }
    }
}
#endif
