import AidesCore
import AidesExecution
import Foundation
import Vapor

struct ClaimedReply: Sendable {
    let owner: AttemptToken
    let run: Run
    var chatID: UUID { run.chatID }
    var origin: UUID { run.inputMessageID }
    let reviewModelID: UUID?
    let isHomeResearch: Bool

    init(owner: AttemptToken, run: Run, reviewModelID: UUID?, isHomeResearch: Bool = false) {
        self.owner = owner
        self.run = run
        self.reviewModelID = reviewModelID
        self.isHomeResearch = isHomeResearch
    }

    func index(in state: ServerState, status: WorkStatus = .running) throws -> Int {
        guard state.workspaceID == owner.workspaceID,
              state.attemptID(for: run.id) == owner.attemptID, run.id == owner.taskID,
              let index = state.runs.firstIndex(where: { $0.id == run.id && $0.status == status }) else {
            throw ObsoleteAttempt()
        }
        return index
    }

    func validate(in state: ServerState, model: ModelProfile, status: WorkStatus = .running) throws {
        let task = state.runs[try index(in: state, status: status)]
        guard task.inputMessageID == origin, task.chatID == chatID, task.modelID == model.id,
              task.inputDigest == run.inputDigest, task.authority == run.authority,
              task.operationSeal == run.operationSeal, task.approvedCloud == run.approvedCloud,
              state.app.settings.reviewModelID == reviewModelID,
              let chat = state.app.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }),
              chat.messages.contains(where: run.matches),
              let current = state.replyProfile(for: task),
              TaskBasis.Model(current) == TaskBasis.Model(model), state.app.canUse(current, interactively: true),
              task.cloudCredentialRevision == run.cloudCredentialRevision,
              task.cloudPreferenceRevision == run.cloudPreferenceRevision,
              run.cloudCredentialRevision == state.app.cloudConnection(for: current)?.credentialRevision,
              model.kind.isLocal || (task.approvedCloud && (task.cloudPreferenceRevision == nil ||
                  task.cloudPreferenceRevision == state.app.settings.preferenceRevision)) else {
            throw StorageError("The original message, model or approval changed. Send a new message.")
        }
        try state.validateRequest(run, model: model)
        let pin = state.context.requests[run.id]
        guard (pin?.homeResearch != nil) == isHomeResearch else { throw ObsoleteAttempt() }
        // The last result may arrive after a comparison lost its authority.
        // Commit checks this claim even when no more calls are needed.
        if let pin, pin.selection?.delivery != nil, !pin.permitsSubagents {
            throw StorageError(SharedSubagentGrant.pairNotice)
        }
        if isHomeResearch {
            // validateRequest checks the frozen grant and exact recipient.
            // Pausing then restoring a source cannot revive an in-flight call.
            guard let pin, pin.needsNewApproval != true, state.context.mail[run.id] == nil,
                  pin.basis?.automaticEpochs == pin.scope.path.map({ state.automaticEpochs?[$0] }),
                  task.submissionID == run.submissionID, task.submissionDigest == run.submissionDigest else {
                throw StorageError("The reviewed research request changed.")
            }
            try state.validateHomeResearch(pin, model: model)
        }
    }
}

struct ObsoleteAttempt: Error {}

struct CallResult: Sendable {
    let id: UUID
    let output: ModelOutput
}

extension ServerState {
    func attemptID(for task: UUID) -> UUID? {
        if let request = context.requests[task] { return request.attemptID }
        return legacyAttempts?[task] ?? runs.first(where: { $0.id == task })?.weeklySave?.attempt
    }

    var claimableReply: Int? { nextReply(alongside: nil) }

    /// Share a pending subscription request with one unrelated foreground
    /// task. A local review alone cannot release the foreground slot.
    fileprivate func nextReply(alongside research: AttemptToken?) -> Int? {
        guard let workspaceID, runs.contains(where: { $0.status == .queued }),
              !runs.contains(where: { $0.status == .running && $0.id != research?.taskID }) else { return nil }
        var reservedChat: UUID?
        if let research {
            guard research.workspaceID == workspaceID,
                  let pin = context.requests[research.taskID], pin.attemptID == research.attemptID,
                  let index = homeRunOffset(research.taskID), runs[index].status == .running,
                  runs[index].chatID == pin.scope.chatID,
                  researchDelivery(research.taskID).pending else { return nil }
            // One check may still be under local review while the other
            // awaits the provider. Reconsider after the next store write.
            if pin.reviewModelID != nil, pin.comparisonConsent != nil,
               pin.homeResearch?.replyCallID == nil, context.calls.values.contains(where: {
                   $0.taskID == research.taskID && $0.attemptID == research.attemptID &&
                       $0.purpose == .review && $0.dispatchedAt != nil && $0.receivedAt == nil
               }) { return nil }
            reservedChat = pin.scope.chatID
        }
        var active = Set<UUID>()
        var blocked = Set<UUID>()
        for index in runs.indices where !runs[index].status.isTerminal {
            let run = runs[index]
            let first = active.insert(run.chatID).inserted
            if let reservedChat {
                // Never skip a predecessor or start more background work.
                guard first, run.chatID != reservedChat, run.handoffID == nil,
                      let request = context.requests[run.id], request.homeResearch == nil else { continue }
            }
            // Keep legacy independent sends compatible, but never let a
            // later ordinary send overtake a waiting or blocked queue item.
            if context.requests[run.id]?.queuedAfter != nil { blocked.insert(run.chatID) }
            if run.status == .queued && (first || !blocked.contains(run.chatID)) { return index }
        }
        return nil
    }

    mutating func claimReply(alongside research: AttemptToken? = nil) throws -> ClaimedReply? {
        guard let workspaceID, let index = nextReply(alongside: research) else { return nil }
        try runs[index].checkAuthority(context.requests[runs[index].id])
        let pending = context.requests[runs[index].id]?.pendingFollowUpAttemptID
        let owner = AttemptToken(workspaceID: workspaceID, taskID: runs[index].id, attemptID: pending ?? UUID())
        if let request = context.requests[owner.taskID], request.queuedAfter != nil,
           request.queueHistoryRevision == nil {
            // The original scope, device, grants and source versions stay
            // frozen. Only already-completed earlier chat pairs may be new.
            let revision = app.revision
            context.requests[owner.taskID]?.queueHistoryRevision = revision
            if let turn = request.deviceTurn {
                devices?.turns.removeAll { $0.chat == request.scope.chatID }
                devices?.turns.append(turn)
            }
        }
        if context.requests[owner.taskID] != nil {
            context.requests[owner.taskID]?.attemptID = owner.attemptID
        } else {
            if legacyAttempts == nil { legacyAttempts = [:] }
            legacyAttempts?[owner.taskID] = owner.attemptID
        }
        transitionRun(at: index, to: .running)
        runs[index].updatedAt = .now
        runs[index].error = nil
        context.replyRevision = app.revision + 1
        revise()
        return .init(owner: owner, run: runs[index], reviewModelID: app.settings.reviewModelID,
                     isHomeResearch: context.requests[owner.taskID]?.homeResearch != nil)
    }

    func consumedLookups(for task: UUID) -> Int {
        let dispatched = context.calls.values.lazy.filter {
            $0.taskID == task && $0.purpose == .lookup && $0.subagent == nil && $0.dispatchedAt != nil
        }.count
        return max(context.requests[task]?.lookupCount ?? 0, dispatched)
    }

    /// Only run inside the state store after the provider has encoded the HTTP
    /// request or MLX has fitted the template. An uncertain handoff costs one slot.
    mutating func reserveCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose, modelID: UUID,
                              reviewing: ContextPurpose? = nil, subagent: SubagentDispatch? = nil) throws {
        try Task.checkCancellation()
        guard context.calls[id] == nil else { throw ObsoleteAttempt() }
        guard (context.requests[claim.run.id]?.homeResearch != nil) == claim.isHomeResearch else {
            throw ObsoleteAttempt()
        }
        if claim.isHomeResearch {
            if context.requests[claim.run.id]?.homeResearch?.subagents != nil {
                try reserveComparisonCall(id, claim: claim, purpose: purpose, modelID: modelID,
                                          reviewing: reviewing, dispatch: subagent)
                return
            }
            try checkHomeResearchCall(claim, purpose: purpose, modelID: modelID, reviewing: reviewing)
        }
        if let pin = context.requests[claim.run.id], let grant = pin.selection?.chatBrowse {
            let currentChat = pin.basis?.target.provider == .chatGPT && grant.chats.map(\.chat) == [pin.scope.chatID]
            let operation = reviewing ?? purpose
            let maxCount = operation == .lookup ? LookupLimits.callsPerRun : (currentChat ? 1 : LookupLimits.callsPerRun + 1)
            guard subagent == nil, (operation == .lookup && currentChat) || operation == .reply,
                  (purpose == .review && modelID == claim.reviewModelID) ||
                    (reviewing == nil && modelID == claim.run.modelID),
                  context.calls.values.filter({ $0.taskID == claim.run.id && $0.purpose == purpose }).count <
                    (purpose == .review ? LookupLimits.callsPerRun + 1 : maxCount)
            else { throw StorageError(ChatBrowseAccess.notice) }
        }
        if let tools = context.requests[claim.run.id]?.selection?.agentTools {
            let reviewingTool = purpose == .review && reviewing == .reply && modelID == claim.reviewModelID
            guard tools.validToolVersion, subagent == nil, reviewingTool || (purpose == .reply && reviewing == nil && modelID == claim.run.modelID),
                  context.calls.values.lazy.filter({ $0.taskID == claim.run.id && $0.purpose == purpose }).count <= tools.maxSteps
            else { throw StorageError("The one-message tool budget was reached.") }
        }
        if context.requests[claim.run.id]?.usesPreferredName == true {
            guard purpose == .reply, reviewing == nil, modelID == claim.run.modelID,
                  !context.calls.values.contains(where: { $0.taskID == claim.run.id }) else {
                throw StorageError("Select the preferred name again for a new reply.")
            }
        }
        let operation = reviewing ?? purpose
        let status: WorkStatus = operation == .title || operation == .extraction ? .completed : .running
        _ = try claim.index(in: self, status: status)
        if claim.run.operationSeal != nil && purpose == .reply {
            let sent = context.calls.values.filter { $0.taskID == claim.run.id && $0.purpose == .reply }
            guard sent.count < OperationLimits.replies else { throw StorageError("Reply handoff limit reached.") }
        }
        if context.requests[claim.run.id]?.selection?.delivery != nil {
            try reserveInlineCall(id, for: claim, purpose: purpose, modelID: modelID,
                                  reviewing: reviewing, dispatch: subagent)
            return
        }
        if let subagent {
            try reserveSubagentCall(id, for: claim, purpose: purpose, modelID: modelID,
                                    reviewing: reviewing, dispatch: subagent)
            return
        }
        if purpose == .lookup {
            let spent = consumedLookups(for: claim.run.id)
            guard var pin = context.requests[claim.run.id], LookupLimits.permitsCall(after: spent),
                  pin.selection?.lookup == true || app.models.contains(where: { $0.id == modelID && $0.kind.isLocal })
            else { throw StorageError("Lookup permission expired or the three-call limit was reached.") }
            pin.lookupCount = spent + 1
            context.requests[claim.run.id] = pin
        }
        context.calls[id] = .init(owner: claim.owner, purpose: purpose, modelID: modelID)
        if claim.isHomeResearch && purpose == .reply {
            context.requests[claim.run.id]?.homeResearch?.replyCallID = id
            // The dispatch stamp is set later in this same transaction. Make
            // the step visible without a client-side timer or a second write.
            let index = try claim.index(in: self)
            runs[index].updatedAt = .now
            context.replyRevision = app.revision + 1
            revise()
        }
    }

    /// The call may finish after cancellation. Account once, without adopting its text.
    @discardableResult
    mutating func receive(_ result: CallResult, for owner: AttemptToken) -> Bool {
        guard receiveUsage(result.id, for: owner, inputTokens: result.output.inputTokens,
                           outputTokens: result.output.outputTokens, networkBytes: result.output.networkBytes)
        else { return false }
        if context.requests[owner.taskID]?.selection?.delivery != nil, context.calls[result.id]?.purpose == .lookup {
            context.calls[result.id]?.inlineResultDigest = try? TaskBasis.fingerprint(
                SubagentProtocol.object(result.output.text))
        }
        if let row = context.calls[result.id], row.purpose == .lookup, row.subagent?.researchSource != nil {
            // Invalid JSON and rejected proposals still cost a call. Only a
            // well-formed selection can establish a new research phase.
            if row.subagent?.researchSource == 0 {
                context.calls[result.id]?.researchResultDigest = try? HomeComparison(result.output.text).receipt
            } else {
                context.calls[result.id]?.researchResultDigest = try? TaskBasis.fingerprint(
                    SubagentProtocol.object(result.output.text))
            }
        }
        return true
    }

    mutating func receiveUsage(_ id: UUID, for owner: AttemptToken, inputTokens: Int?,
                               outputTokens: Int?, networkBytes: Int) -> Bool {
        guard workspaceID == owner.workspaceID, var record = context.calls[id],
              record.taskID == owner.taskID, record.attemptID == owner.attemptID,
              record.dispatchedAt != nil, record.receivedAt == nil else { return false }
        record.receivedAt = .now
        record.inputTokens = inputTokens
        record.outputTokens = outputTokens
        record.networkBytes = networkBytes
        context.calls[id] = record
        context.replyRevision = app.revision + 1
        app.metrics.requests += 1
        app.metrics.inputTokens += inputTokens ?? 0
        app.metrics.outputTokens += outputTokens ?? 0
        app.metrics.networkBytes += networkBytes
        return true
    }

    // Only a fixed host question without evidence, operations or prior
    // lookups can omit dispatch. Recheck the same links at commit time.
    func canClarifyLocally(_ policy: DispatchPolicy) -> Bool {
        let plan = policy.plan
        let id = policy.claim.run.id
        guard plan.purpose == .reply, plan.presentationOffer == nil,
              !plan.trace.restricted, plan.trace.sources.isEmpty, plan.coverage.missing == 0,
              plan.input.history.isEmpty, plan.input.attachments.isEmpty, plan.input.excerpts.isEmpty,
              plan.input.blocks.allSatisfy({ $0.citation == DeviceTurn.citation && $0.kind == .progress }),
              !plan.dependencies.mail, !plan.dependencies.deviceOperation, plan.dependencies.uses.isEmpty,
              let chat = app.chats.first(where: { $0.id == policy.claim.chatID }),
              let pin = context.requests[id], pin.selection == nil, pin.projectWork == nil,
              context.mail[id] == nil, pendingChatAttachments?[id] == nil else { return false }
        if plan.queuedClarification != nil {
            // A later sibling may have answered the question independently.
            // Match the adjacent pair and its durable queue receipt by ID.
            guard plan.chartClarification == nil, policy.model.kind.isLocal,
                  pin.steering.sequence == 0, !pin.hasQuestion, pin.queueHistoryRevision != nil,
                  let parent = pin.queuedAfter, let prior = context.requests[parent],
                  prior.projectWork != nil, prior.basisVersion == 2,
                  prior.scope.workspaceID == pin.scope.workspaceID, prior.scope.path == pin.scope.path,
                  let run = runs.first(where: { $0.id == parent }), run.status == .completed,
                  run.operationSeal != nil, run.inputMessageID == prior.origin, run.chatID == chat.id,
                  let end = context.traces[parent]?.completedAtRevision, end <= pin.historyEnd,
                  context.traces[parent]?.restricted == true, !canReplay(run, for: pin, local: true),
                  let i = chat.messages.firstIndex(where: { $0.id == pin.origin }), i >= 2,
                  chat.messages[i-1].role == .assistant, chat.messages[i-1].id == parent,
                  chat.messages[i-2].role == .user, chat.messages[i-2].id == prior.origin,
                  prior.followUps?.contains(where: { item in
                      let receipt = item.display
                      return item.deviceID == pin.deviceID && receipt.mode == .queue && receipt.status == .started &&
                          receipt.taskID == parent && receipt.chatID == chat.id && receipt.originMessageID == prior.origin &&
                          receipt.queuedTaskID == id && receipt.id == pin.origin
                  }) == true, !context.calls.values.contains(where: { $0.taskID == id }) else { return false }
        } else {
            // A withheld preference also records an omission. Only the first
            // message can receive the standalone chart question.
            guard plan.chartClarification != nil, chat.messages.first?.id == policy.claim.origin else { return false }
        }
        return !context.calls.values.contains { $0.attemptID == policy.claim.owner.attemptID } &&
            !components.receipts.values.contains { $0["task"]?.uuid == id }
    }

    mutating func completeLocalClarification(_ policy: DispatchPolicy, elapsed: Int) throws {
        try policy.validate(self, verifyFiles: false)
        let queued = policy.plan.queuedClarification
        guard canClarifyLocally(policy), let question = queued ?? policy.plan.chartClarification else {
            throw ObsoleteAttempt()
        }
        var trace = policy.plan.trace
        trace.calls = 0
        trace.estimatedBytes = 0
        trace.firstTextMilliseconds = elapsed
        if queued != nil { trace.restricted = true }
        context.finalCoverage = (policy.claim.run.id, 0, queued == nil ? 0 : 1)
        try commitReply(policy.claim, model: policy.model, trace: trace, completion: .clarification(question))
    }

    mutating func completeEditInquiry(_ claim: ClaimedReply, model: ModelProfile,
                                      language: ProjectEditInquiry.Language) throws {
        guard editInquiryLanguage(claim.run) == language else { throw ObsoleteAttempt() }
        let index = try claim.index(in: self)
        let inquiry = ProjectEditInquiry(source: priorEdit(for: index))
        runs[index].editInquiry = inquiry
        var trace = ContextTrace()
        trace.restricted = true
        try commitReply(claim, model: model, trace: trace, completion: .clarification(inquiry.answer(language)))
    }

    mutating func completeAreaClarification(_ claim: ClaimedReply, model: ModelProfile, question: String) throws {
        var trace = ContextTrace()
        trace.restricted = true
        try commitReply(claim, model: model, trace: trace, completion: .clarification(question))
    }

    mutating func completeReply(_ claim: ClaimedReply, model: ModelProfile, result: CallResult,
                                trace: ContextTrace, history: [ModelMessage] = [], prepared: PreparedReply? = nil) throws {
        try commitReply(claim, model: model, trace: trace, completion: .model(result, prepared), history: history)
    }

    private enum ReplyCompletion {
        case model(CallResult, PreparedReply?)
        case clarification(String)
    }

    private mutating func commitReply(_ claim: ClaimedReply, model: ModelProfile, trace: ContextTrace,
                                      completion: ReplyCompletion, history: [ModelMessage] = []) throws {
        try Task.checkCancellation()
        try claim.validate(in: self, model: model)
        let index = try claim.index(in: self)
        let id = claim.run.id
        guard let chat = app.chats.firstIndex(where: { $0.id == claim.chatID }),
              let message = app.chats[chat].messages.firstIndex(where: { $0.id == claim.origin }),
              !app.chats[chat].messages.contains(where: { $0.id == id }) else { throw ObsoleteAttempt() }
        // A late model answer must not become an ordinary durable reply
        // after the private review or the source grant expired.
        if components.receipts.values.contains(where: { $0["task"]?.uuid == id && $0["mail"] == .bool(true) }) {
            guard context.mail[id]?.active(id,in:self) == true else { throw ObsoleteAttempt() }
        }
        var saved = trace
        if context.requests[id]?.selection?.chatBrowse != nil || context.requests[id]?.selection?.agentTools != nil || claim.isHomeResearch || context.requests[id]?.selection?.delivery != nil ||
            context.requests[id]?.usesPreferredName == true ||
            context.requests[id]?.sensitiveReply != nil ||
            CloudBoundary.classify(app.chats[chat].messages[message].text) != .ordinary {
            saved.restricted = true
            saved.localReplayRevision = nil
            saved.localHistory = nil
            saved.localMemory = nil
        }
        var text: String
        let presentation: MessagePresentation?
        switch completion {
        case .model(let result, let prepared):
            guard prepared?.matches(claim, result) != false,
                  context.calls[result.id]?.purpose == .reply, context.calls[result.id]?.modelID == model.id,
                  receive(result, for: claim.owner) else { throw ObsoleteAttempt() }
            if claim.isHomeResearch {
                let report = PresentationProposal.parse(result.output.text, offer: nil)
                guard prepared == nil, history.isEmpty, report.isPlainAnswer,
                      !report.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ModelExecutionError.unexpectedResponse
                }
                text = report.text
                guard context.requests[id]?.homeResearch?.replyCallID == result.id else { throw ObsoleteAttempt() }
                context.requests[id]?.homeResearch?.answerDigest = LocalImport.digest(Data(text.utf8))
                presentation = nil
            } else {
                text = prepared?.validatedText(claim: claim, trace: trace, state: self) ??
                    PresentationProposal.parse(result.output.text, offer: nil).text
                let cards = prepareChatCards(task: id, trace: trace)
                presentation = adoptPresentation(prepared, claim: claim, trace: trace, text: text, cards: cards)
            }
            saved.inputTokens += result.output.inputTokens ?? 0
        case .clarification(let question):
            guard !claim.isHomeResearch else { throw ObsoleteAttempt() }
            text = question
            presentation = nil
        }
        if saved.tracksReplyCopies && pendingChatAttachments?[id] == nil && context.mail[id] == nil && !history.isEmpty {
            recordEchoes(of: id, question: app.chats[chat].messages[message].text, answer: text,
                         history: history, trace: &saved)
        }
        transitionRun(at: index, to: .completed)
        runs[index].updatedAt = .now
        if context.mail[id] != nil {
            context.mail[id]?.reply = text
            // Source locations include content digests. Omission text and
            // attachment labels can also identify the selected item.
            saved.sources.removeAll()
            saved.omissions.removeAll()
            saved.attachmentLabels = nil
            if context.mail[id]?.serviceUse != nil {
                text = context.requests[id]?.componentLocale?.lowercased().hasPrefix("zh") == true
                    ? "服务回复已过期。请重新选择来源，查看最新结果。"
                    : "Private service reply expired. Select the source again to see the current result."
            } else if context.mail[id]?.driveUse != nil {
                text = "Private Drive reply expired. Select Google Drive again to review the current file."
            } else {
                text = context.mail[id]?.log == true
                    ? "Private log reply expired. Select a log line again."
                    : "Private mail reply expired. Request it again to review the current message."
            }
            saved.restricted = true
            saved.localReplayRevision = nil
            saved.localHistory = nil
            saved.localMemory = nil
        }
        app.chats[chat].messages.insert(Message(text, role: .assistant, id: id, presentation: presentation),
                                        at: message + 1)
        saved.completedAtRevision = app.revision + 1
        if pendingChatAttachments?[id] != nil {
            saved.restricted = true
            saved.localReplayRevision = nil
            saved.localHistory = nil
            saved.localMemory = nil
        }
        context.traces[id] = saved
        if !claim.isHomeResearch, context.requests[id]?.selection?.chatBrowse == nil, context.requests[id]?.selection?.agentTools == nil, context.requests[id]?.selection?.delivery == nil,
           context.requests[id]?.usesPreferredName != true {
            indexCompletedTurn(claim.run)
            maintainMemory(claim.run)
        }
        discardChatAttachments(for: id)
        context.replyRevision = app.revision + 1
        revise()
    }

    mutating func stopReply(_ claim: ClaimedReply, status: WorkStatus, reason: String, needsApproval: Bool = false) throws {
        guard status == .failed || status == .waiting else { throw ObsoleteAttempt() }
        let index = try claim.index(in: self)
        transitionRun(at: index, to: status)
        runs[index].updatedAt = .now
        runs[index].error = reason
        if needsApproval {
            let task = claim.run.id
            context.requests[task]?.needsNewApproval = true
            if context.requests[task]?.basis?.subagentVersion != nil {
                // Resumption is disallowed. No withdrawn private excerpt
                // should remain available for a later turn.
                for (id, row) in agentReceipts(task) where row["status"] == .string("excerpt") {
                    components.receipts[id] = nil
                }
                context.pendingChatCards[task] = nil
            }
        }
        if status.isTerminal { discardChatAttachments(for: claim.run.id) }
        context.replyRevision = app.revision + 1
        revise()
    }

    mutating func cancelReply(_ id: UUID) throws -> Bool {
        guard let index = runs.firstIndex(where: { $0.id == id }) else { throw Abort(.notFound) }
        let reply = runs[index]
        if reply.status == .cancelled { return false }
        guard !reply.status.isTerminal else { throw Abort(.conflict, reason: "The reply has already finished.") }
        transitionRun(at: index, to: .cancelled)
        runs[index].approvedCloud = false
        runs[index].updatedAt = .now
        discardChatAttachments(for: id)
        context.replyRevision = app.revision + 1
        revise()
        return reply.status == .running
    }
}

extension StateStore where State == ServerState {
    func claimQueuedReply(alongside research: AttemptToken? = nil) throws -> ClaimedReply? {
        let current = snapshot()
        guard current.nextReply(alongside: research) != nil else { return nil }
        return try update { try $0.claimReply(alongside: research) }
    }
}
