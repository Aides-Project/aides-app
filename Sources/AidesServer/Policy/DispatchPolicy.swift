import AidesCore
import AidesExecution
import Foundation

struct ApprovalExpired: LocalizedError {
    let errorDescription: String?
    init(_ error: any Error) {
        errorDescription = (error as? StorageError)?.errorDescription ??
            "The approved sources or connection changed. Review your selection and send a new message."
    }
}

/// The plan is immutable from review through handoff. The local reviewer
/// inherits the proposed operation's checks, never its destination or quota.
struct DispatchPolicy: Sendable {
    let claim: ClaimedReply
    let model: ModelProfile
    private(set) var plan: ContextPlan
    let registry: ComponentRegistry
    var agentToolStep: Int?
    var documentJob: DocumentReview.Job?
    var browseCheck: (@Sendable (ServerState, UUID?) throws -> Void)?
    #if DEBUG
    // Injected only by the offline two-device fixture. A regular lookup
    // pin and a web/terminal approval cannot opt into this experiment.
    var checkSyntheticWalk: (@Sendable (ServerState) throws -> Void)?
    #endif
    var lookupDeadline: ContinuousClock.Instant?
    private(set) var localLookupWatch: LocalLookupWatch?
    // Remote calls have transport inactivity and resource timeouts. The
    // shorter planning timer belongs to historical bounded lookups only.
    private(set) var transportTimedLookup = false

    mutating func timeLookup(until deadline: ContinuousClock.Instant, clock: LookupClock, continuing: Bool) {
        self.clock = clock
        lookupDeadline = deadline
        transportTimedLookup = continuing && !model.kind.isLocal && plan.purpose == .lookup
        localLookupWatch = continuing && model.kind == .mlx && plan.purpose == .lookup
            ? LocalLookupWatch(clock: clock) : nil
    }
    var clock = LookupClock()
    var subagent: SubagentDispatch?
    // Only the coordinator for a team working entirely from reviewed local
    // documents sets this. Dispatch authority still comes from subagent.
    var localDocumentCoordination = false
    var comparison: HomeComparisonStep?
    // The host re-derives this bounded view from the accepted message at
    // every authorization check. The planner cannot supply replacement text.
    var subagentSource: String?

    /// A sizing snapshot for ordinary lookup pages before an input exists.
    /// Dedicated workflows take their own snapshot after their scope checks.
    static func meter(claim: ClaimedReply, model: ModelProfile, purpose: ContextPurpose,
                      in state: ServerState) throws -> ContextPlan.Meter? {
        try checkedMeter(claim: claim, model: model, purpose: purpose, in: state, policy: nil, prepared: nil)
    }

    private static func checkedMeter(claim: ClaimedReply, model: ModelProfile, purpose: ContextPurpose,
                                     in state: ServerState, policy: Self?,
                                     prepared: ContextPlan.Meter?) throws -> ContextPlan.Meter? {
        // Only the active execution contract may see its own task totals.
        // Background requests, side questions and isolated deliveries keep
        // their original payloads. A meter is never a new authority.
        guard purpose == .lookup || purpose == .reply,
              policy?.plan.sideQuestionID == nil, policy?.plan.dependencies.mail != true, !claim.isHomeResearch,
              let pin = state.context.requests[claim.owner.taskID],
              pin.modelID == model.id, pin.attemptID == claim.owner.attemptID,
              pin.basis?.selectionPolicy == AppState.currentInputPolicy,
              pin.needsNewApproval != true, pin.sensitiveReply == nil, pin.handoffDigest == nil,
              state.context.mail[pin.taskID] == nil else { return nil }
        let ordinary = pin.basisVersion == 1 && pin.basis?.defaultTools == true && pin.permitsDefaultTools
        let tools = pin.basisVersion == 12 && policy?.agentToolStep != nil &&
            pin.selection?.agentTools?.offer.version == AgentToolOffer.currentVersion
        // Single-chat subscription reads and project edit proposals seal
        // their own exact frames. Never append text after either seal.
        let currentChat = model.kind == .chatGPT && pin.selection?.chatBrowse?.chats.map(\.chat) == [pin.scope.chatID]
        let browse = pin.basisVersion == 13 && policy?.browseCheck != nil && pin.permitsContinuedPlanning && !currentChat
        let project = policy != nil && pin.projectWork?.version == ProjectAuthority.rules && pin.permitsContinuedPlanning &&
            policy?.plan.dependencies.projectTool == nil
        let analysis = policy != nil && pin.basisVersion == 1 && pin.selection?.analysisDocuments != nil &&
            pin.selection?.acceptsAnalysis(local: model.kind.isLocal) == true && pin.permitsContinuedPlanning &&
            (policy?.documentJob != nil || purpose == .reply)
        guard ordinary || pin.continuingTeam || tools || browse || project || analysis else { return nil }
        let usage = try state.executionTokenUsage(for: pin.taskID, modelID: model.id, purpose: purpose)
        guard usage.fits else { throw ExecutionBudgetExceeded() }
        if usage.limit != nil { _ = try claim.reserveFinalAnswer(in: state, for: model) }
        let previous: HostActionRecord? = claim.run.hostReview.flatMap { action in
            guard pin.basis?.defaultTools == true, action.attempt != claim.owner.attemptID,
                  action.status == .returned || action.status == .failed,
                  action.resultDigest != nil, action.running != true else { return nil }
            return action
        }
        if let prepared, prepared.matches(claim, model: model, purpose: purpose, usage: usage, previous: previous) {
            return prepared
        }
        return ContextPlan.Meter(usage, model: model, purpose: purpose, previous: previous,
            elapsed: Date.now.timeIntervalSince(claim.run.createdAt), cost: .init(in: state, for: pin.taskID),
            method: pin.basis?.method, owner: claim.owner)
    }

    func metered(in state: ServerState, prepared: ContextPlan.Meter? = nil) throws -> Self {
        guard let meter = try Self.checkedMeter(claim: claim, model: model, purpose: plan.purpose,
                                              in: state, policy: self, prepared: prepared) else { return self }
        var result = self
        result.plan = try plan.metered(meter)
        return result
    }

    func checkDeadline() throws {
        try Task.checkCancellation()
        guard !transportTimedLookup else { return }
        if let end = localLookupWatch?.deadline ?? lookupDeadline, clock.now() >= end { throw LookupTimedOut() }
    }

    /// Legacy generation limits and the reserve for fitting locally.
    func outputLimit(for purpose: ContextPurpose) -> Int {
        if plan.sideQuestionID != nil { return min(purpose.outputLimit, 256) }
        if purpose == .lookup && plan.dependencies.projectTool != nil { return ContextPurpose.reply.outputLimit }
        return purpose.outputLimit
    }

    /// Only a fresh grant may change the generation contract. A review
    /// model, side question or dedicated workflow keeps its own limit.
    func generationBudget(for purpose: ContextPurpose, in state: ServerState) throws -> ModelRequest.GenerationBudget {
        guard purpose == plan.purpose, purpose == .lookup || purpose == .reply,
              plan.sideQuestionID == nil, let pin = state.context.requests[claim.run.id],
              pin.attemptID == claim.owner.attemptID, pin.modelID == model.id, pin.permitsContinuedPlanning,
              pin.recordsDocument || (pin.continuingTeam && pin.basis?.continuingWindow == true)
        else { return .fixed }
        if model.kind == .mlx {
            return .localWindow(try pin.executionWindow(modelID: model.id, purpose: purpose, operationReview: false))
        }
        if model.kind == .chatGPT, pin.basis?.method == .chatGPTSubscription {
            return .subscriptionEvents
        }
        // A model name or estimated input size does not establish a provider
        // output maximum. Use the service default only where supported.
        // Never remove the numeric guard on a user-budgeted cloud request.
        if let method = pin.basis?.method, method.kind == model.kind, method.allowsDefaultOutputLimit,
           pin.selection?.executionTokenLimit == nil {
            return .providerDefault
        }
        return .fixed
    }

    var status: WorkStatus {
        plan.purpose == .title || plan.purpose == .extraction ? .completed : .running
    }

    func validate(_ state: ServerState, verifyFiles: Bool = true, committingBrowseReply: UUID? = nil) throws {
        try Task.checkCancellation()
        do {
            // Retirement cancels the run and purges its private turn in
            // one transaction. Report the expired grant before the stale
            // attempt, even if a model handoff was already queued.
            if plan.dependencies.mail && state.context.mail[claim.owner.taskID] == nil {
                throw StorageError("Private access expired. Select the source again.")
            }
            try claim.validate(in: state, model: model, status: status)
            // Delivery of an Area change is a host transaction, never a prompt.
            guard state.context.requests[claim.run.id]?.selection?.areaChange == nil else { throw ObsoleteAttempt() }
            let browsing = state.context.requests[claim.run.id]?.selection?.chatBrowse != nil
            guard browsing == (browseCheck != nil) else { throw ObsoleteAttempt() }
            if let browseCheck {
                guard plan.trace.restricted, plan.trace.approved, !claim.isHomeResearch, agentToolStep == nil,
                      subagent == nil, comparison == nil, plan.sideQuestionID == nil,
                      plan.purpose == .reply || plan.purpose == .lookup, plan.input.history.isEmpty,
                      plan.input.excerpts.isEmpty, plan.input.preference == nil,
                      plan.input.attachments.isEmpty, plan.input.userUpdates.isEmpty,
                      (plan.input.responseFunctions != nil) == (model.kind == .openAI)
                else { throw ObsoleteAttempt() }
                try browseCheck(state, committingBrowseReply)
            } else if let pin = state.context.requests[claim.run.id], let tools = pin.selection?.agentTools {
                guard tools.validToolVersion, let step = agentToolStep, step >= 0, tools.maxSteps.map({ step <= $0 }) ?? true, plan.trace.restricted,
                      plan.input.history.isEmpty, plan.input.excerpts.isEmpty, plan.input.preference == nil,
                      plan.input.attachments.isEmpty, plan.input.userUpdates.isEmpty,
                      plan.input.blocks.allSatisfy({ $0.kind == .progress }),
                      plan.input.blocks.count == step, plan.purpose == .reply,
                      (plan.input.responseFunctions != nil) == (model.kind == .openAI),
                      plan.dependencies.uses.isEmpty, plan.sideQuestionID == nil, subagent == nil, comparison == nil
                else { throw ObsoleteAttempt() }
            } else if let step = agentToolStep {
                guard plan.ordinaryToolStep == step, !claim.isHomeResearch,
                      let pin = state.context.requests[claim.run.id], let offer = pin.ordinaryHostOffer,
                      offer == state.agentToolOffer(for: pin.deviceID), let access = AgentToolAccess(ordinary: offer),
                      step >= 0, access.stepLimit.map({ step <= $0 }) ?? true, plan.purpose == .reply,
                      plan.sideQuestionID == nil, subagent == nil, comparison == nil,
                      !plan.steering.noLookup, plan.inlineComparison == nil,
                      claim.run.operationSeal == nil, claim.run.editSeal == nil, claim.run.handoffID == nil,
                      (plan.input.responseFunctions != nil) == (model.kind == .openAI)
                else { throw ObsoleteAttempt() }
            } else {
                guard plan.ordinaryToolStep == nil else { throw ObsoleteAttempt() }
                if plan.input.responseFunctions != nil {
                    #if DEBUG
                    guard let checkSyntheticWalk, model.kind == .openAI, plan.purpose == .reply,
                          plan.trace.restricted, subagent == nil, comparison == nil, plan.sideQuestionID == nil,
                          let pin = state.context.requests[claim.run.id], pin.selection?.lookup == true,
                          pin.selection?.agentTools == nil, !pin.permitsSubagents, !claim.isHomeResearch,
                          plan.input.history.isEmpty, plan.input.excerpts.isEmpty, plan.input.preference == nil,
                          plan.input.attachments.isEmpty, plan.input.userUpdates.isEmpty else { throw ObsoleteAttempt() }
                    try checkSyntheticWalk(state)
                    #else
                    throw ObsoleteAttempt()
                    #endif
                }
            }
            if !claim.isHomeResearch {
                guard comparison == nil, subagent?.researchSource == nil else { throw ObsoleteAttempt() }
                if let subagent { try subagent.validate(self, in: state) }
            }
            // An older host may have admitted this turn before the current
            // transfer checks. Validate the user's original, not a model
            // prompt, summary or output instruction, on restart as well.
            if let pin = state.context.requests[claim.run.id],
               let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
               let original = chat.messages.first(where: { $0.id == pin.origin }) {
                try pin.validateRecall(of: original.text, state: state)
                // Recheck the actual frame, including after refit or resume.
                // A plan may use fewer sources than admitted, never more.
                if let limits = pin.basis?.sourceLimits {
                    let kinds = Set(plan.trace.sources.map(\.kind))
                    let noHistory = plan.input.history.isEmpty && !kinds.contains(.history)
                    guard limits.chat || (plan.input.excerpts.isEmpty &&
                            noHistory),
                          limits.facts || !kinds.contains(.memory),
                          limits.instructions || (plan.input.preference == nil &&
                            !kinds.contains(.instruction)) else {
                        throw StorageError("Review the requested sources before continuing.")
                    }
                }
            }
            if let delivery = state.context.requests[claim.run.id]?.selection?.delivery {
                guard !claim.isHomeResearch, plan.inlineComparison != nil,
                      let original = state.app.chats.first(where: { $0.id == claim.chatID })?
                        .messages.first(where: claim.run.matches),
                      delivery.permitsInline(original.text, local: model.kind.isLocal) else {
                    throw StorageError(SharedSubagentGrant.pairNotice)
                }
                try validateInlineComparison(in: state)
            } else if plan.inlineComparison != nil {
                throw ObsoleteAttempt()
            }
            if !claim.isHomeResearch, let pin = state.context.requests[claim.run.id],
               pin.basis?.subagentVersion != nil, pin.selection?.delivery == nil {
                guard let original = state.app.chats.first(where: { $0.id == claim.chatID })?
                    .messages.first(where: claim.run.matches) else { throw ObsoleteAttempt() }
                try pin.checkTeamInput(original.text, local: model.kind.isLocal)
            }
            if claim.isHomeResearch { try validateHomeResearchPlan(in: state) }
            if let pin = state.context.requests[claim.run.id], pin.usesPreferredName {
                try validatePreferredName(pin, in: state)
            }
            guard plan.sideQuestionID == nil else { throw ObsoleteAttempt() }
            if plan.purpose == .lookup || plan.purpose == .reply {
                let pin = state.context.requests[claim.owner.taskID]
                let steering = pin?.steering ?? .init()
                guard plan.steering == steering else { throw SteeringChanged() }
                guard plan.input.userUpdates == steering.entries.map(\.text) else { throw ObsoleteAttempt() }
                try steering.validateDevices(in: state)
                if !model.kind.isLocal, let pin, pin.queuedAfter != nil || steering.sequence > 0 {
                    guard pin.preferenceRevision == state.app.settings.preferenceRevision,
                          pin.permitsCloudFollowUp(contextRevision: state.contextRevision),
                          pin.queuedAfter == nil || claim.run.cloudPreferenceRevision == nil,
                          plan.input.preference == nil || claim.run.cloudPreferenceRevision == pin.preferenceRevision
                    else { throw StorageError("Review these updates and the receiving model again.") }
                }
                if steering.sequence > 0 {
                    let approved = model.kind.isLocal
                        ? plan.input.localOnly && steering.entries.allSatisfy { $0.cloudModel == nil }
                        : claim.run.approvedCloud && pin?.sensitiveReply == nil &&
                            steering.entries.allSatisfy {
                                $0.cloudModel == TaskBasis.Model(model) &&
                                    $0.cloudPreferenceRevision == state.app.settings.preferenceRevision &&
                                    CloudBoundary.classify($0.text) == .ordinary
                            }
                    guard approved else { throw StorageError("Review these updates and the receiving model again.") }
                }
            } else if !plan.input.userUpdates.isEmpty {
                throw StorageError("Updates belong to the active task only.")
            }
            if let tool = plan.dependencies.projectTool {
                guard let pin = state.context.requests[claim.owner.taskID] else { throw ObsoleteAttempt() }
                try tool.validate(self, pin: pin, state: state, verifyFiles: verifyFiles)
            }
            try checkPurpose(state)
            try validateServiceReceipt(state)
            if let pin = state.context.requests[claim.owner.taskID] {
                try plan.dependencies.validate(pin, state: state, registry: registry, verifyFiles: verifyFiles, input: plan.input)
            }
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch is SteeringChanged { throw SteeringChanged() }
        catch ModelExecutionError.inputLimit { throw ModelExecutionError.inputLimit }
        catch { throw ApprovalExpired(error) }
    }

    /// Preserve the receipt dependency across fitting and local review. The
    /// only recipient after a service answer is the approved reply route.
    private func validateServiceReceipt(_ state: ServerState) throws {
        let task = claim.owner.taskID
        let turn = state.context.mail[task]
        if plan.dependencies.serviceReceipt == nil && turn?.serviceUse == nil { return }
        if plan.purpose == .title && plan.dependencies.serviceReceipt == nil { return }
        guard plan.purpose == .reply, plan.dependencies.mail, let turn, let use = turn.serviceUse,
              plan.dependencies.serviceReceipt == use.receipt, turn.active(task, in: state),
              turn.evidence[use.receipt] != nil,
              let row = state.components.receipts[use.receipt], row["mail"] == .bool(true),
              row["task"] == .id(task), row["binding"] == .id(turn.binding), row["status"] == .string("ok"),
              let approver = row["approver"]?.uuid else { throw ComponentAdapterError.denied }
        try state.requirePairedDevice(approver)
    }

    /// Called in the same transaction that reserves an actual dispatch.
    /// A timed out cloud handoff cannot be replayed with the old consent.
    func checkServiceDestination(_ recipient: ModelProfile, purpose: ContextPurpose, in state: ServerState) throws {
        guard plan.dependencies.serviceReceipt != nil else { return }
        guard let basis = state.context.requests[claim.owner.taskID]?.basis,
              (purpose == .reply && basis.target == TaskBasis.Model(recipient)) ||
              (purpose == .review && recipient.kind.isLocal && basis.reviewer == TaskBasis.Model(recipient)),
              !state.context.calls.values.contains(where: {
                  $0.taskID == claim.owner.taskID && $0.purpose == .reply && $0.dispatchedAt != nil
              }) else {
            throw ApprovalExpired(StorageError("Review the service and receiving model again."))
        }
    }

    private func matchesAcceptedMessage(_ state: ServerState) throws -> Bool {
        let message = plan.input.currentMessage
        guard message.sourceMessageID == claim.origin else { return false }
        if claim.isHomeResearch, let comparison, let pin = state.context.requests[claim.run.id],
           let delivery = pin.homeResearch?.delivery {
            // Derive each input again from the frozen grant and original.
            guard pin.comparisonConsent == .v2, subagentSource == nil,
                  let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
                  let accepted = chat.messages.first(where: claim.run.matches),
                  LocalImport.digest(Data(accepted.text.utf8)) == claim.run.inputDigest,
                  accepted.text.utf8.elementsEqual(delivery.question(for: .answer).utf8)
            else { return false }
            let role: ComparisonDelivery.Role
            switch comparison.source {
            case 0: role = .planning
            case 1: role = .first
            case 2: role = .second
            case nil: role = .answer
            default: return false
            }
            return delivery.question(for: role).utf8.elementsEqual(message.text.utf8)
        }
        guard !claim.isHomeResearch, subagent?.id != nil else {
            return subagentSource == nil && LocalImport.digest(Data(message.text.utf8)) == claim.run.inputDigest
        }
        guard let pin = state.context.requests[claim.run.id],
              let chat = state.app.chats.first(where: { $0.id == claim.chatID }) else { return false }
        let original = try claim.run.acceptedInput(in: chat, request: pin).message
        guard original.id == claim.origin, LocalImport.digest(Data(original.text.utf8)) == claim.run.inputDigest,
              subagentSource == nil || !plan.input.blocks.contains(where: { $0.kind == .reference })
        else { return false }
        let expected = try SubagentMessage(original.text).project(source: subagentSource)
        return expected.utf8.elementsEqual(message.text.utf8)
    }

    private func checkPurpose(_ state: ServerState) throws {
        let input = plan.input
        let pin = state.context.requests[claim.owner.taskID]
        let invalid = StorageError("The model input does not match the approved task. Send a new message.")
        guard input.currentMessage.role == .user,
              input.blocks.allSatisfy({ plan.purpose.allowed.contains($0.kind) }) else { throw invalid }
        let identities = input.blocks.filter { $0.citation == ContextRequest.agentCitation }
        if !identities.isEmpty {
            guard plan.purpose == .reply, subagent == nil, !claim.isHomeResearch,
                  let pin, let chat = state.app.aideChat,
                  let expected = pin.agentIdentity(in: chat, local: model.kind.isLocal),
                  identities == [expected], identities[0].text.utf8.elementsEqual(expected.text.utf8)
            else { throw invalid }
        }
        if plan.purpose != .reply {
            guard input.history.isEmpty, input.preference == nil, input.attachments.isEmpty, input.excerpts.isEmpty,
                  plan.purpose == .lookup || input.blocks.isEmpty else { throw invalid }
        }
        if let work = pin?.projectWork, plan.purpose == .reply {
            guard model.kind.isLocal, input.localOnly, plan.trace.restricted, !work.operations.isEmpty,
                  input.blocks.contains(where: { $0.kind == .progress && $0.label == "Verified project operations" })
            else { throw invalid }
        }
        switch plan.purpose {
        case .reply, .lookup:
            if let preference = input.preference {
                guard pin?.basis?.isolated != true,
                      model.kind.isLocal || claim.run.cloudPreferenceRevision == preference.revision,
                      preference.revision == state.app.settings.preferenceRevision,
                      preference.text == state.app.settings.preference.prefix(2_000) else { throw invalid }
            }
            if pin?.selection?.messageOnly == true {
                guard plan.purpose == .reply, input.history.isEmpty, input.excerpts.isEmpty,
                      input.blocks.isEmpty, input.attachments.isEmpty, input.userUpdates.isEmpty,
                      input.preference == nil else { throw invalid }
            }
            // The scoped stage has already reconstructed the accepted
            // original, controls, references and exact role-specific bytes.
            guard try plan.inlineComparison != nil || matchesAcceptedMessage(state),
                  model.kind.isLocal || (input.attachments.isEmpty && !input.localOnly),
                  pin == nil || (plan.dependencies.taskID == claim.run.id &&
                      plan.dependencies.attemptID == claim.owner.attemptID &&
                      plan.dependencies.local == model.kind.isLocal) else { throw invalid }
            if pin?.selection?.canvasRevision != nil || plan.dependencies.canvasRevision != nil {
                guard let pin, let grant = plan.dependencies.canvasRevision else { throw invalid }
                try grant.check(pin, plan: plan, state: state)
            }
            if let pin, pin.selection?.canvasSummary != nil {
                guard plan.purpose == .reply, state.hasCanvasInput(pin),
                      CanvasInputGrant.isSchemaOnly(plan) else { throw invalid }
            }
            if subagent != nil {
                guard !input.blocks.contains(where: { $0.citation == DeviceTurn.citation }) else { throw invalid }
            } else if let pin, let turn = pin.deviceTurn, pin.basis?.deviceDigest != nil {
                let blocks = input.blocks.filter { $0.citation == DeviceTurn.citation }
                let available = model.kind.isLocal && turn.hasFileAccess(in: state, scope: pin.scope)
                let team = pin.continuingTeam && documentJob == nil
                guard blocks.count == 1, let text = blocks.first?.text,
                      text == turn.modelFacts(available: false, team: team) ||
                        (available && text == turn.modelFacts(available: true, team: team))
                else { throw invalid }
            }
            // Lookup accounting is shared with two narrowly scoped calls.
            // Neither a file grant nor a document job authorizes discovery.
            if let job = documentJob {
                let source = SourceUse.document(job.document, job.version, .full)
                guard plan.purpose == .lookup, plan.dependencies.projectTool == nil,
                      subagent == nil, comparison == nil, !claim.isHomeResearch,
                      let choice = pin?.selection, choice.analysisDocuments?.contains(job.document) == true,
                      choice.acceptsAnalysis(local: model.kind.isLocal),
                      plan.dependencies.mandatory == [source], plan.dependencies.uses == [source],
                      plan.dependencies.lookup.isEmpty, input.responseFunctions == nil,
                      input.blocks.contains(where: { $0.kind == .reference }),
                      input.blocks.allSatisfy({ block in
                          if block.citation == DeviceTurn.citation { return pin?.deviceTurn != nil && block.kind == .progress }
                          return block.kind == .reference && plan.dependencies.blocks[block.citation] == [source]
                      }) else { throw invalid }
            } else if plan.purpose == .lookup {
                guard let pin else { throw invalid }
                if plan.dependencies.projectTool != nil {
                    // Dispatch.validate has just rebuilt this exact offer and
                    // rechecked its sealed edit, attempt, live grant and files.
                    guard pin.editIntent != nil, claim.run.editSeal != nil, input.responseFunctions == nil,
                          subagent == nil, comparison == nil, !claim.isHomeResearch else { throw invalid }
                } else {
                    guard pin.explicitLookup(local: model.kind.isLocal) || pin.permitsSubagents ||
                        (claim.isHomeResearch && comparison != nil && subagent != nil && pin.permitsResearchSubagents)
                    else { throw invalid }
                }
            }
        case .title:
            guard let first = ChatTitleGeneration.source(for: claim, in: state),
                  input.currentMessage.text == String(first.text.prefix(2000)) else { throw invalid }
        case .extraction, .review, .summary:
            // Review can only be derived from a validated cloud plan below.
            throw invalid
        }
    }
}
