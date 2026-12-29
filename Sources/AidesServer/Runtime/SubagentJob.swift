import AidesCore
import AidesExecution
import Foundation

struct SubagentJob: Sendable {
    enum Material: Equatable, Sendable {
        case message
        case document(UUID)
        case operation(SourceLocation, Int?, String)
    }

    var progress: SubagentProgress
    let material: Material
    var goal: String
    var messageSource: String?
    var locations = Set<SourceLocation>()
    enum Verification: String, Encodable, Sendable { case exactTitleFilter }
    var verification: Verification?
    // In-memory only. Never accept proof text or a result count from a job proposal.
    var titleProof: TurnSession.TitleFieldEvidence?
    var mayReadNext = false
    var requestedPage = false
    var previous: SubagentProtocol.Report?
    var result: SubagentProtocol.Report?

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

    func permitsGoal(_ candidate: String, in parent: ContextPlan, otherReports: [String] = []) -> Bool {
        let input = SubagentMessage(parent.input.currentMessage.text)
        guard input.allows(goal: candidate, source: messageSource),
              let message = try? input.project(source: messageSource),
              let assigned = try? references(in: parent) else { return false }
        if messageSource?.hasPrefix("I") == true,
           candidate.utf8.elementsEqual(SubagentProtocol.sectionCheck.utf8) { return true }
        let citations = Set(assigned.map(\.citation))
        var visible = [message] + assigned.flatMap { [$0.label, $0.text] } +
            [previous?.report, result?.report].compactMap { $0 }
        // Only a completed task has actually received its original goal.
        // A correction may repeat that task's own terminology, even when
        // the coordinator used the same check for a second source.
        if result != nil, progress.stage == .completed { visible.append(goal) }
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
        let verification: Verification?
        let source: SubagentProgress.Source
        let sourceOrdinal: Int?
        let result: SubagentProtocol.Report?
        let previous: SubagentProtocol.Report?
    }
    var update: Update {
        .init(id: progress.ordinal, round: progress.round, goal: goal, status: progress.stage.rawValue,
              reason: progress.failure, verification: verification, source: progress.source, sourceOrdinal: progress.sourceOrdinal,
              result: result, previous: previous)
    }
}

struct SubagentSession: Sendable {
    let runtime: TurnPreparation
    let model: ModelProfile
    let parent: ContextPlan
    let deadline: ContinuousClock.Instant
    var comparison: HomeComparison?

    var claim: ClaimedReply { runtime.claim }
    var store: StateStore<ServerState> { runtime.gateway.store }

    func policy(job: SubagentJob?, round: Int, instructions: String, packet: String,
                references: [ContextBlock]) throws -> DispatchPolicy {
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
            guard job.permitsGoal(job.goal, in: parent) else { throw SubagentProtocol.Invalid() }
            message = .init(role: .user, text: try input.project(source: job.messageSource),
                            localOnly: message.localOnly, sourceMessageID: message.sourceMessageID)
        }
        let input = ModelContext(applicationInstructions: instructions, currentMessage: message)
        let fitted = try ContextBudget(model: model, purpose: .lookup).fit(input, blocks: blocks, scores: [:])
        var trace = ContextTrace()
        try deps.fit(fitted, trace: &trace)
        let plan = ContextPlan(purpose: .lookup, input: fitted, trace: trace, dependencies: deps)
        var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: runtime.registry)
        let digest = try TaskBasis.fingerprint([TaskBasis.fingerprint(parent.trace.sources),
                                               LocalImport.digest(Data(try fitted.reviewableText().utf8))])
        policy.subagent = .init(id: job?.progress.id, round: round, digest: digest)
        policy.subagentSource = job?.messageSource
        policy.clock = runtime.clock
        policy.lookupDeadline = min(deadline, runtime.clock.now() + .seconds(35))
        return policy
    }
}
