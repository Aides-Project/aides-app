import AidesCore
import AidesExecution
import Foundation

struct ProjectToolResult: Sendable {
    var observation: String
    var calls = 0
    var tokens = 0
    var reads = 0
    var nextStep = 0
    var versions = [String: String]()

    mutating func record(_ plan: ProjectEditPlan, local: Bool) {
        let line = Self.receipt(plan, local: local)
        if !local || nextStep == 0 {
            observation = line
        } else if !plan.items.isEmpty {
            observation += "\nEdit step \(nextStep + 1): " + line
        }
        nextStep += 1
        guard local, !plan.items.isEmpty, plan.items.allSatisfy({
            $0.status == .verified && $0.kind == .modify && $0.afterDigest != nil
        }) else {
            versions.removeAll()
            return
        }
        for item in plan.items { versions[item.name] = item.afterDigest }
        if nextStep > 1 {
            observation = "Host project edit results: verified=\(versions.count) distinct files across \(nextStep) edit steps. Refer to the host's net diff. Do not add the per-step file counts."
        }
    }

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
        var existing = ProjectToolResult(observation: "")
        while existing.nextStep < ProjectToolEdit.maxSteps {
            let step = existing.nextStep
            let operation = try ProjectToolEdit.operation(run: claim.run.id, step: step)
            do {
                guard let prior = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                    operation: operation, commands: nil, step: step) else { break }
                existing.record(prior, local: local)
            } catch is SteeringChanged {
                existing.observation += " The previous review is no longer valid. No replacement was sent."
                if !(await gateway.store.snapshot().context.requests[pin.taskID]?.steering.readOnly ?? true) {
                    existing.observation += " Ask the user for a fresh edit request."
                }
                return existing
            } catch ProjectIO.changed where step > 0 {
                // An older resource device may reject a statusStep query.
                // Preserve the verified prefix but never infer completion or
                // permit further edits on the strength of that prefix.
                let state = await gateway.store.snapshot()
                try WorkspaceSession.current?.validate(in: state)
                let scope = try operations.toolScope(claim, model, state)
                guard scope.grant.remoteSelection != nil else { throw ProjectIO.changed }
                existing.versions.removeAll()
                existing.observation += " Later results are unknown. Do not claim completion or repeat any action."
                return existing
            }
            if existing.versions.isEmpty { break }
        }
        if existing.nextStep > 0 {
            if local { existing.observation += " Report only recorded edits. Unrecorded steps were not resumed." }
            return existing
        }
        return try await planProjectEdits(pin, intent: intent, model: model, message: message,
                                          deadline: deadline, result: existing)
    }

    func planProjectEdits(_ pin: ContextRequest, intent: ProjectEditIntent, model: ModelProfile, message: ModelMessage,
                          deadline: ContinuousClock.Instant, result initial: ProjectToolResult,
                          checkExit: Int32? = nil) async throws -> ProjectToolResult {
        var result = initial
        let local = model.kind.isLocal
        let planned = await gateway.store.snapshot().context.requests[pin.taskID]?.steering ?? .init()
        if planned.readOnly {
            result.observation += " No further project edits were dispatched after the user narrowed the task."
            return result
        }
        let operations = OperationGateway(registry: registry)
        let operation = try ProjectToolEdit.operation(run: claim.run.id, step: result.nextStep)
        let loop = AgentLoop()
        let spent = await gateway.store.snapshot().consumedLookups(for: pin.taskID)
        guard LookupLimits.permitsProjectLookup(after: spent, for: pin),
              case .lookup = loop.next(eligible: true, consumed: spent, reads: result.reads, now: clock.now(), deadline: deadline) else {
            throw StorageError(ProjectEditPlanningIssue.limit.rawValue)
        }
        let offer: ProjectToolOffer
        do {
            offer = try await operations.projectToolOffer(claim: claim, model: model, store: gateway.store,
                                                         continuing: checkExit == nil ? nil : result.versions)
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch ComponentAdapterError.limit {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.size.rawValue))
        } catch ComponentAdapterError.invalid {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.encoding.rawValue))
        } catch {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.unavailable.rawValue))
        }
        if let directory = try intent.reviewingDirectory(planned).directoryPath {
            try Task.checkCancellation()
            guard clock.now() < deadline else { throw CancellationError() }
            let command = try offer.directoryCommand(directory, operation: operation)
            guard let plan = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                                                                  operation: operation, commands: [command],
                                                                  steering: planned) else {
                throw UnconfirmedEffect()
            }
            return ProjectToolResult(observation: ProjectToolResult.receipt(plan, local: local))
        }
        var offsets = [String: Int]()
        let proposal: ProjectToolSteps
        let proposedWith: SteeringSnapshot
        do {
            while true {
                try Task.checkCancellation()
                let current = await gateway.store.snapshot()
                let consumed = current.consumedLookups(for: pin.taskID)
                guard LookupLimits.permitsProjectLookup(after: consumed, for: pin),
                      case .lookup(let until) = loop.next(eligible: true, consumed: consumed, reads: result.reads,
                                                          now: clock.now(), deadline: deadline) else {
                    throw StorageError(ProjectEditPlanningIssue.limit.rawValue)
                }
                let updates = current.context.requests[pin.taskID]?.steering ?? .init()
                if updates.readOnly {
                    result.observation += " No further project edits were dispatched after the user narrowed the task."
                    return result
                }
                let planning = try offer.planning(message, pin: pin, model: model, state: current, offsets: offsets,
                                                  checkExit: checkExit).incorporating(updates, model: model)
                guard let dispatch = planning.dependencies.projectTool else { throw UnconfirmedEffect() }
                var policy = DispatchPolicy(claim: claim, model: model, plan: planning, registry: registry)
                policy.clock = clock
                policy.lookupDeadline = until
                try policy.checkDeadline()
                let response: CallResult
                do { response = try await lookup(policy, deadline: until) }
                catch is SteeringChanged { continue }
                try await gateway.account(response, owner: claim.owner)
                result.calls += 1
                result.tokens += response.output.inputTokens ?? 0
                let state = await gateway.store.snapshot()
                do { try policy.validate(state) }
                catch is SteeringChanged { continue }
                try policy.checkDeadline()
                let output = response.output.text
                if let requested = try dispatch.window?.request(output, offer: offer) {
                    result.reads += requested.count
                    let next = offsets.merging(requested) { _, center in center }
                    guard local, offsets != next, result.reads <= LookupLimits.readsPerAttempt else {
                        throw ProjectToolProposal.Invalid()
                    }
                    offsets = next
                    continue
                }
                let grant = try intent.validate(request: pin, run: claim.run, state: state, workspace: registry.workspace)
                proposedWith = updates
                proposal = try ProjectToolSteps(output, dispatch: dispatch, intent: intent, grant: grant,
                                                message: message.text, step: result.nextStep)
                try policy.checkDeadline()
                break
            }
        } catch ComponentAdapterError.limit {
            throw ApprovalExpired(StorageError(ProjectEditPlanningIssue.size.rawValue))
        } catch is ProjectToolProposal.Invalid {
            if checkExit != nil {
                result.observation += " No valid correction was proposed. No check was repeated."
                return result
            }
            // Do not fall through into a different operation, check or component
            // to compensate for an incomplete edit proposal.
            throw StorageError(ProjectEditPlanningIssue.proposal.rawValue)
        }
        let start = result.nextStep
        let ids = try (0...start + proposal.later.count).map { try ProjectToolEdit.operation(run: claim.run.id, step: $0) }
        let steps = ids.enumerated().map { index, id in AgentLoop.Step(id: id, requires: Set(ids.prefix(index))) }
        while result.nextStep < steps.count {
            try Task.checkCancellation()
            let index = result.nextStep
            let ready = loop.next(eligible: false, consumed: spent, reads: result.reads,
                now: clock.now(), deadline: deadline, steps: steps, completed: Set(ids.prefix(index)))
            guard clock.now() < deadline, case .perform(let id) = ready, id == ids[index] else {
                throw UnconfirmedEffect()
            }
            let commands: [ProjectToolEdit]
            if index == start {
                commands = proposal.first
            } else {
                let batch = proposal.later[index - start - 1]
                var expected = [String: String]()
                for item in batch {
                    guard let digest = item.beforeDigest, digest == result.versions[item.name] else { throw ProjectIO.changed }
                    expected[item.name] = digest
                }
                let current = try await operations.projectToolOffer(claim: claim, model: model, store: gateway.store,
                                                                    continuing: expected)
                commands = try ProjectToolSteps.commands(batch, from: current)
            }
            try Task.checkCancellation()
            guard clock.now() < deadline else { throw CancellationError() }
            // A review request throws ApprovalWait after its journal entry and
            // wait state are durable. A new attempt only reads recorded steps.
            do {
                guard let plan = try await operations.runProjectEdits(claim: claim, model: model, store: gateway.store,
                    operation: id, commands: commands, step: index, steering: proposedWith) else { throw UnconfirmedEffect() }
                result.record(plan, local: local)
            } catch is SteeringChanged {
                result.observation += " Remaining edits were not sent after a change in the user's instructions."
                return result
            }
            if result.versions.isEmpty && result.nextStep < steps.count {
                result.observation += " Further dependent edits were not performed."
                break
            }
        }
        try Task.checkCancellation()
        return result
    }
}
