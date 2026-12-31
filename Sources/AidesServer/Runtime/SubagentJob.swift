import AidesCore
import AidesExecution
import Foundation

struct SubagentJob: Codable, Sendable {
    enum Material: Codable, Equatable, Sendable {
        case message
        case document(UUID)
        case operation(SourceLocation, Int?, String)
    }

    var progress: SubagentProgress
    let material: Material
    var goal: String
    var fixedGoal: SubagentProtocol.FixedGoal?
    var messageSource: String?
    var locations = Set<SourceLocation>()
    var mayReadNext = false
    var requestedPage = false
    var previous: SubagentProtocol.Report?
    var result: SubagentProtocol.Report?
    // Private checkpoint only. A report never authorizes a new recipient or
    // source. The call and its literal evidence must survive independent checks.
    var resultCall: UUID?
    var previousCall: UUID?
    var priorChecks = Set<String>()
    // Only the settled call identity survives a rejected worker report.
    // Neither its text nor new instructions enter a correction.
    var invalidReportCall: UUID?
    var correctionRound: Int?

    var canCorrect: Bool {
        progress.continuing && progress.stage == .failed && progress.failure == .unverified &&
            invalidReportCall != nil && correctionRound == nil && result == nil && resultCall == nil &&
            !requestedPage && progress.round < Int.max
    }

    var correctingReport: Bool { correctionRound == progress.round }

    /// Ignore harmless formatting changes when detecting repeats. Reading a
    /// new page changes the assignment and can justify the same question.
    func checkKey(_ proposed: String) throws -> String {
        let task = proposed.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return try TaskBasis.fingerprint([task] + locations.map { try TaskBasis.fingerprint($0) }.sorted())
    }

    /// Project only blocks the final recipient can actually see. For instance,
    /// a titles-only answer must never delegate a full private row.
    func references(in parent: ContextPlan) throws -> [ContextBlock] {
        if material == .message { return [] }
        let blocks = parent.input.blocks.filter { block in
            guard block.kind == .reference, block.offers == nil,
                  let sources = parent.dependencies.blocks[block.citation], sources.count == 1,
                  let source = parent.trace.sources.first(where: { $0.id == block.citation }) else { return false }
            switch material {
            case .message: return false
            case .document(let id):
                return source.location.id == id && sources.contains(.document(id, source.location.version, .full))
            case .operation(let target, let revision, _):
                return locations.contains(source.location) && sources.contains(.operation(target, revision))
            }
        }
        guard !blocks.isEmpty, locations.isSubset(of: Set(parent.trace.sources.filter { item in
            blocks.contains(where: { $0.citation == item.id })
        }.map(\.location))) else { throw SubagentProtocol.Invalid() }
        return blocks
    }

    /// A fixed instruction contains no text from the planner. Validate the
    /// binding instead of guessing that its words came from another file.
    /// A missing tag (including earlier checkpoints) takes the custom path.
    func permitsAssignment(in parent: ContextPlan) -> Bool {
        guard let fixedGoal else { return permitsGoal(goal, in: parent) }
        guard progress.local == (fixedGoal == .checkDocument), progress.continuing, case .document = material,
              progress.source == .document, progress.sourceOrdinal != nil,
              messageSource == nil, locations.isEmpty, priorChecks.isEmpty,
              progress.round == 1 || (progress.round == 2 && correctingReport),
              goal.utf8.elementsEqual(fixedGoal.rawValue.utf8),
              SubagentMessage(parent.input.currentMessage.text).allows(goal: goal, source: nil),
              let assigned = try? references(in: parent) else { return false }
        return assigned.count == 1
    }

    func permitsGoal(_ candidate: String, in parent: ContextPlan, otherReports: [String] = [],
                     initialGoal: String? = nil) -> Bool {
        let input = SubagentMessage(parent.input.currentMessage.text)
        guard input.allows(goal: candidate, source: messageSource),
              let message = try? input.project(source: messageSource),
              let assigned = try? references(in: parent) else { return false }
        let citations = Set(assigned.map(\.citation))
        var visible = [message] + assigned.flatMap { [$0.label, $0.text] } +
            [previous?.report, result?.report].compactMap { $0 }
        // Only a completed task has actually received its original goal.
        // A correction may repeat that task's own terminology, even when
        // the coordinator used the same check for a second source.
        if result != nil, progress.stage == .completed {
            visible.append(goal)
            // The caller can attest to its own first completed assignment
            // in this session. Never copy the earlier text into a new frame.
            if progress.continuing, previousCall != nil, let initialGoal { visible.append(initialGoal) }
        }
        var other = otherReports
        for block in parent.input.blocks where !citations.contains(block.citation) && block.kind != .progress {
            other.append(block.label)
            other.append(block.text)
        }
        other += parent.input.history.map(\.text)
        other += parent.input.excerpts.map(\.text)
        if let preference = parent.input.preference { other.append(preference.text) }
        return SubagentMessage.allows(candidate, given: visible.joined(separator: "\n"), withholding: other)
    }

    struct Update: Encodable {
        let id: Int
        let round: Int
        let goal: String
        let status: String
        let reason: SubagentProgress.Failure?
        let source: SubagentProgress.Source
        let sourceOrdinal: Int?
        let result: SubagentProtocol.Report?
        let previous: SubagentProtocol.Report?
        let canCorrect: Bool?
    }
    var update: Update {
        .init(id: progress.ordinal, round: progress.round, goal: goal, status: progress.stage.rawValue,
              reason: progress.failure, source: progress.source, sourceOrdinal: progress.sourceOrdinal,
              result: result, previous: previous, canCorrect: canCorrect ? true : nil)
    }
}

struct SubagentSession: Sendable {
    let runtime: TurnPreparation
    let model: ModelProfile
    let parent: ContextPlan
    // Bounded legacy comparisons keep their original deadline. A continuing
    // team has no elapsed-time budget across workers, follow-ups or recovery.
    let legacyDeadline: ContinuousClock.Instant?
    var continuing: Bool { legacyDeadline == nil }
    var deadline: ContinuousClock.Instant {
        // Only the individual provider handoff has a watchdog in v2.
        legacyDeadline ?? runtime.clock.now() + .seconds(35)
    }
    var comparison: HomeComparison?

    init(runtime: TurnPreparation, model: ModelProfile, parent: ContextPlan, deadline: ContinuousClock.Instant?) {
        self.runtime = runtime
        self.model = model
        self.parent = parent
        legacyDeadline = deadline
    }

    var claim: ClaimedReply { runtime.claim }
    var store: StateStore<ServerState> { runtime.gateway.store }

    func policy(job: SubagentJob?, round: Int, instructions: String, packet: String,
                references: [ContextBlock]) async throws -> DispatchPolicy {
        guard model.id == claim.run.modelID, round > 0 else { throw ObsoleteAttempt() }
        var deps = PlanDependencies(local: model.kind.isLocal, scopeRevision: parent.dependencies.scopeRevision,
                                    taskID: claim.run.id, attemptID: claim.owner.attemptID)
        // Include all parent dependencies in the private authorization check.
        // Never include them in the request to a child.
        deps.lookup = parent.dependencies.uses
        var blocks = [ContextBlock]()
        blocks.append(.init(.progress, citation: "job", label: job == nil ? "Team status" : "Assigned check", text: packet))
        for block in references {
            guard let uses = parent.dependencies.blocks[block.citation], !uses.isEmpty else { throw ObsoleteAttempt() }
            deps.blocks[block.citation] = uses
            blocks.append(block)
        }
        var message = parent.input.currentMessage
        if let job {
            let input = SubagentMessage(message.text)
            guard job.permitsAssignment(in: parent) else { throw SubagentProtocol.Invalid() }
            message = .init(role: .user, text: try input.project(source: job.messageSource),
                            localOnly: message.localOnly, sourceMessageID: message.sourceMessageID)
        }
        let input = ModelContext(applicationInstructions: instructions, currentMessage: message)
        let budget = ContextBudget(model: model, purpose: .lookup)
        var fitted = try budget.fit(input, blocks: blocks, scores: [:])
        if continuing, model.kind == .mlx, let job, case .document = job.material {
            fitted.localDocumentCheck = true
            guard budget.accommodates(fitted) else { throw ModelExecutionError.inputLimit }
        }
        var trace = ContextTrace()
        try deps.fit(fitted, trace: &trace)
        let plan = ContextPlan(purpose: .lookup, input: fitted, trace: trace, dependencies: deps)
        var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: runtime.registry)
        // The same immutable frame must be reviewed, billed and sent. Include
        // the optional task-level meter before binding the dispatch digest.
        if continuing { policy = try policy.metered(in: await store.snapshot()) }
        let digest = try TaskBasis.fingerprint([TaskBasis.fingerprint(parent.trace.sources),
                                               LocalImport.digest(Data(try policy.plan.input.reviewableText().utf8))])
        policy.subagent = .init(id: job?.progress.id, round: round, digest: digest)
        policy.subagentSource = job?.messageSource
        let until = continuing ? deadline : min(deadline, runtime.clock.now() + .seconds(35))
        policy.timeLookup(until: until, clock: runtime.clock, continuing: continuing)
        return policy
    }
}
