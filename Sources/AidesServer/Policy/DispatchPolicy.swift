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
    let plan: ContextPlan
    let registry: ComponentRegistry
    var agentToolStep: Int?
    var browseCheck: (@Sendable (ServerState, UUID?) throws -> Void)?
    #if DEBUG
    // Injected only by the offline two-device fixture. A regular lookup
    // pin and a web/terminal approval cannot opt into this experiment.
    var checkSyntheticWalk: (@Sendable (ServerState) throws -> Void)?
    #endif
    var refinement: LocalRefinement?
    var lookupDeadline: ContinuousClock.Instant?
    var clock = LookupClock()
    var subagent: SubagentDispatch?
    var comparison: HomeComparisonStep?
    // The host re-derives this bounded view from the accepted message at
    // every authorization check. The planner cannot supply replacement text.
    var subagentSource: String?

    func checkDeadline() throws {
        if let lookupDeadline, clock.now() >= lookupDeadline { throw LookupTimedOut() }
    }

    /// A project proposal must fit as one complete batch. Use the existing
    /// answer limit only for this isolated step, never a wider context.
    func outputLimit(for purpose: ContextPurpose) -> Int {
        if plan.sideQuestionID != nil { return min(purpose.outputLimit, 256) }
        if purpose == .lookup && plan.dependencies.projectTool != nil { return ContextPurpose.reply.outputLimit }
        return purpose.outputLimit
    }

    var status: WorkStatus {
        plan.purpose == .title || plan.purpose == .extraction ? .completed : .running
    }

    private func inputAudience(_ pin: ContextRequest) -> TurnOmission.Audience {
        let scope = pin.inputAudience
        guard scope == .directAnswer else { return scope }
        return plan.purpose == .reply && subagent == nil && comparison == nil &&
            plan.sideQuestionID == nil && plan.dependencies.projectTool == nil ? .directAnswer : .ordinary
    }

    // validateRecall rechecks the frozen adjacent pair against the live
    // snapshot. Also verify what survived fitting. Only the original, whole
    // local pair may enter this reply, never an excerpt or a different role.
    private func matchesAdjacentReply(_ pin: ContextRequest, in chat: Chat) -> Bool {
        guard pin.basis?.adjacentReplyDigest != nil, model.kind.isLocal, !claim.run.approvedCloud,
              plan.purpose == .reply, plan.sideQuestionID == nil, comparison == nil, subagent == nil,
              plan.input.history.count == 2, plan.trace.sources.isEmpty,
              plan.input.attachments.isEmpty, plan.input.userUpdates.isEmpty,
              let end = chat.messages.firstIndex(where: { $0.id == pin.origin }), end >= 2 else { return false }
        // An ordinary message carries a required sender block. This scope
        // has no target or device actions, so only the frozen sender facts
        // can appear here. Progress, offers and lookup results are not history.
        if let turn = pin.deviceTurn {
            guard let digest = pin.basis?.deviceDigest, (try? TaskBasis.fingerprint(turn)) == digest,
                  turn.target == nil, turn.action == nil, !turn.clarify,
                  plan.input.blocks.count == 1, let block = plan.input.blocks.first,
                  block.kind == .progress, block.citation == DeviceTurn.citation,
                  block.label == "Device scope", block.offers == nil,
                  block.text.utf8.elementsEqual(turn.modelFacts(available: false).utf8) else { return false }
        } else {
            guard pin.basis?.deviceDigest == nil, plan.input.blocks.isEmpty else { return false }
        }
        let pair = plan.input.history
        guard pair[0].role == .user, pair[1].role == .assistant else { return false }
        return zip(pair, chat.messages[(end-2)..<end]).allSatisfy { item, original in
            item.sourceMessageID == original.id && item.text.utf8.elementsEqual(original.text.utf8)
        }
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
                guard tools.validToolVersion, let step = agentToolStep, (0...tools.maxSteps).contains(step), plan.trace.restricted,
                      plan.input.history.isEmpty, plan.input.excerpts.isEmpty, plan.input.preference == nil,
                      plan.input.attachments.isEmpty, plan.input.userUpdates.isEmpty,
                      plan.input.blocks.allSatisfy({ $0.kind == .progress }),
                      plan.input.blocks.count == step, plan.purpose == .reply,
                      (plan.input.responseFunctions != nil) == (model.kind == .openAI),
                      plan.dependencies.uses.isEmpty, plan.sideQuestionID == nil, subagent == nil, comparison == nil
                else { throw ObsoleteAttempt() }
            } else {
                guard agentToolStep == nil else { throw ObsoleteAttempt() }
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
                    let exactReply = pin.basis?.adjacentReplyDigest != nil && plan.purpose == .reply
                    let noHistory = plan.input.history.isEmpty && !kinds.contains(.history)
                    guard limits.chat || (plan.input.excerpts.isEmpty &&
                            (exactReply ? matchesAdjacentReply(pin, in: chat) : noHistory)),
                          limits.facts || !kinds.contains(.memory),
                          limits.instructions || (plan.input.preference == nil &&
                            !kinds.contains(.instruction)) else {
                        throw StorageError("Review the requested sources before continuing.")
                    }
                }
                // Steering amends an existing task. Its frames always carry
                // the original question, so an update that requires its own
                // text alone cannot safely continue this attempt.
                let updates = pin.steering.entries.map { RecallDirections($0.text) }
                if updates.contains(where: { $0.currentOnly || $0.excludePreferences }) {
                    throw StorageError("Send this follow-up as a separate message without earlier sources.")
                }
                if plan.input.preference != nil && RecallDirections(original.text).excludePreferences {
                    throw StorageError("Review the reply preference before sending.")
                }
            }
            if !model.kind.isLocal, let pin = state.context.requests[claim.run.id],
               let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
               let index = chat.messages.firstIndex(where: { $0.id == pin.origin }),
               let issue = browsing
                    ? ChatBrowseAccess.cloudIssue(chat.messages[index].text, prior: chat.messages[..<index])
                    : TurnOmission.cloudIssue(chat.messages[index].text, prior: chat.messages[..<index],
                                                   messageOnly: pin.basis?.lookupScope == .messageOnly,
                                                   audience: inputAudience(pin),
                                                   reviewedMessageOnly: pin.selection?.limitedToMessage == true) {
                throw StorageError(issue)
            }
            // A local team still has separate recipients. A steered
            // cloud turn was checked above only for its original question.
            if let delivery = state.context.requests[claim.run.id]?.selection?.delivery {
                guard !claim.isHomeResearch, plan.inlineComparison != nil,
                      let original = state.app.chats.first(where: { $0.id == claim.chatID })?
                        .messages.first(where: claim.run.matches),
                      delivery.permitsInline(original.text, local: model.kind.isLocal) else {
                    throw StorageError(TurnOmission.audienceNotice)
                }
                try validateInlineComparison(in: state)
            } else if plan.inlineComparison != nil {
                throw ObsoleteAttempt()
            } else if !claim.isHomeResearch, let pin = state.context.requests[claim.run.id],
               model.kind.isLocal ? pin.basis?.subagentVersion != nil : !plan.input.userUpdates.isEmpty {
                guard let original = state.app.chats.first(where: { $0.id == claim.chatID })?
                    .messages.first(where: claim.run.matches),
                    !ModelInputAudience.isRestricted(original.text, updates: plan.input.userUpdates)
                else { throw StorageError(TurnOmission.audienceNotice) }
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
            if plan.sideQuestionID != nil {
                try validateSideQuestion(in: state)
                return
            }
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
                                    CloudBoundary.classify($0.text) == .ordinary &&
                                    TurnOmission.cloudIssue($0.text, prior: [], audience: .ordinary) == nil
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
                try plan.dependencies.validate(pin, state: state, registry: registry, verifyFiles: verifyFiles)
            }
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch is SteeringChanged { throw SteeringChanged() }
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
                guard blocks.count == 1, let text = blocks.first?.text,
                      text == turn.modelFacts(available: false) || (available && text == turn.modelFacts(available: true))
                else { throw invalid }
            }
            if plan.purpose == .lookup {
                guard let pin, model.kind.isLocal || pin.selection?.lookup == true ||
                    (claim.isHomeResearch && comparison != nil && subagent != nil && pin.permitsResearchSubagents)
                else { throw invalid }
            }
        case .title:
            guard let first = ChatTitleGeneration.source(for: claim, in: state),
                  input.currentMessage.text == String(first.text.prefix(2000)) else { throw invalid }
        case .extraction:
            guard let pass = refinement, let current = LocalRefinement(claim.run.id, state: state),
                  current.pin.attemptID == claim.owner.attemptID, current.turn.revision == pass.turn.revision,
                  TaskBasis.Model(current.profile) == TaskBasis.Model(pass.profile),
                  current.text == pass.text, input.currentMessage.text == pass.text else { throw invalid }
        case .review, .summary:
            // Review can only be derived from a validated cloud plan below.
            throw invalid
        }
    }
}
