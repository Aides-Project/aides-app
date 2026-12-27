import AidesCore
import AidesExecution
import Foundation

struct ProjectToolResult: Sendable {
    let observation: String
    var calls = 0
    var tokens = 0

    static func receipt(_ plan: ProjectEditPlan, local: Bool) -> String {
        // A cloud reply may not receive project details or even a list of
        // file statuses. The host renders the authoritative receipt separately.
        guard local else {
            return "Project results are private. Refer to the host's file review. Do not claim any write succeeded."
        }
        if plan.items.isEmpty { return "No project changes were necessary. No files were written." }
        if let item = plan.items.first, item.directoryPaths != nil {
            return "Directory creation status: \(item.status.rawValue). Only verified means created. No files were written."
        }
        let groups = Dictionary(grouping: plan.items, by: { $0.status.rawValue })
        let summary = groups.keys.sorted().map { "\($0)=\(groups[$0]?.count ?? 0)" }.joined(separator: ", ")
        return "Host project edit results: \(summary). Only verified means written. Report any gaps. Do not invent changes."
    }
}

extension TurnPreparation {
    /// Called once per running claim, before independent checks and ordinary
    /// evidence lookups. The operation journal, not a prompt or checkpoint,
    /// determines what survives cancellation, approval and reconnect.
    func projectEdits(_ pin: ContextRequest, model: ModelProfile, message: ModelMessage,
                      deadline: ContinuousClock.Instant) async throws -> ProjectToolResult? {
        guard let intent = pin.editIntent else { return nil }
        guard useLoop, pin.basis != nil, pin.handoffDigest == nil, pin.sensitiveReply == nil,
              pin.selection?.canvasSummary == nil, pin.selection?.canvasRevision == nil else {
            throw ApprovalExpired(StorageError("Review the current project edit request and send it again."))
        }
        let local = model.kind.isLocal
        guard local || (pin.selection?.lookup == true && !intent.needsDiscovery) else {
            return ProjectToolResult(observation: "No project write was attempted. Choose a local model for project file access.")
        }
        try Task.checkCancellation()
        let operations = OperationGateway(registry: registry)
        let operation = try ProjectToolEdit.operation(run: claim.run.id)
        if let prior = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                                                            operation: operation, commands: nil) {
            return ProjectToolResult(observation: ProjectToolResult.receipt(prior, local: local))
        }
        let loop = AgentLoop()
        let spent = await gateway.store.snapshot().consumedLookups(for: pin.taskID)
        guard LookupLimits.permitsProjectLookup(after: spent, for: pin),
              case .lookup = loop.next(eligible: true, consumed: spent, reads: 0, now: clock.now(), deadline: deadline) else {
            throw StorageError(ProjectEditPlanningIssue.limit.rawValue)
        }
        let offer: ProjectToolOffer
        do {
            offer = try await operations.projectToolOffer(claim: claim, model: model, store: gateway.store)
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch ComponentAdapterError.limit {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.size.rawValue))
        } catch ComponentAdapterError.invalid {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.encoding.rawValue))
        } catch {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.unavailable.rawValue))
        }
        if let directory = intent.directoryPath {
            try Task.checkCancellation()
            guard clock.now() < deadline else { throw CancellationError() }
            let command = try offer.directoryCommand(directory, operation: operation)
            guard let plan = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                                                                  operation: operation, commands: [command]) else {
                throw UnconfirmedEffect()
            }
            return ProjectToolResult(observation: ProjectToolResult.receipt(plan, local: local))
        }
        var offsets = [String: Int]()
        var calls = 0, tokens = 0, reads = 0
        let commands: [ProjectToolEdit]
        do {
            while true {
                try Task.checkCancellation()
                let current = await gateway.store.snapshot()
                let consumed = current.consumedLookups(for: pin.taskID)
                guard LookupLimits.permitsProjectLookup(after: consumed, for: pin),
                      case .lookup(let until) = loop.next(eligible: true, consumed: consumed, reads: reads,
                                                          now: clock.now(), deadline: deadline) else {
                    throw StorageError(ProjectEditPlanningIssue.limit.rawValue)
                }
                let planning = try offer.planning(message, pin: pin, model: model, state: current, offsets: offsets)
                guard let dispatch = planning.dependencies.projectTool else { throw UnconfirmedEffect() }
                var policy = DispatchPolicy(claim: claim, model: model, plan: planning, registry: registry)
                policy.clock = clock
                policy.lookupDeadline = until
                try policy.checkDeadline()
                let response = try await lookup(policy, deadline: until)
                try await gateway.account(response, owner: claim.owner)
                calls += 1
                tokens += response.output.inputTokens ?? 0
                let state = await gateway.store.snapshot()
                try policy.validate(state)
                try policy.checkDeadline()
                let output = response.output.text
                if let requested = try dispatch.window?.request(output, offer: offer) {
                    reads += requested.count
                    let next = offsets.merging(requested) { _, center in center }
                    guard local, offsets != next, reads <= LookupLimits.readsPerAttempt else {
                        throw ProjectToolProposal.Invalid()
                    }
                    offsets = next
                    continue
                }
                let grant = try intent.validate(request: pin, run: claim.run, state: state, workspace: registry.workspace)
                commands = try offer.commands(from: output, run: pin.taskID, intent: intent, grant: grant,
                                              limitedTo: dispatch.includeContents ? nil : message.text,
                                              window: dispatch.window)
                try policy.checkDeadline()
                break
            }
        } catch ComponentAdapterError.limit {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.size.rawValue))
        } catch is ProjectToolProposal.Invalid {
            // Do not fall through into a different operation, check or component
            // to compensate for an incomplete edit proposal.
            throw StorageError(ProjectEditPlanningIssue.proposal.rawValue)
        }
        try Task.checkCancellation()
        let ready = loop.next(eligible: false, consumed: spent + calls, reads: reads, now: clock.now(), deadline: deadline,
                              steps: [.init(id: operation, requires: [])])
        guard case .perform(let id) = ready, id == operation else { throw UnconfirmedEffect() }
        // A review request throws ApprovalWait after its journal entry and wait
        // state are durable. AgentRuntime releases the worker and resumes by ID.
        guard let plan = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                                                              operation: id, commands: commands) else {
            throw UnconfirmedEffect()
        }
        try Task.checkCancellation()
        return ProjectToolResult(observation: ProjectToolResult.receipt(plan, local: local),
                                 calls: calls, tokens: tokens)
    }
}
