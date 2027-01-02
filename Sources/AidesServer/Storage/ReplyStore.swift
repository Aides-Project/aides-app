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

struct ExecutionBudgetExceeded: Error, LocalizedError {
    static let notice = "This task does not have enough tokens left to reserve the next model request. Review the task budget before sending a new message."
    var errorDescription: String? { Self.notice }
}

/// One snapshot for both the planner and the atomic dispatch decision.
/// Pending calls include received responses without complete usage details.
struct ExecutionTokenUsage: Sendable, Equatable {
    let limit: Int?
    let window: Int
    private(set) var calls = 0
    // An in-transaction reservation still consumes budget but cannot be
    // described as a dispatch, a cache hit or a charge to the model.
    private(set) var sent = 0
    private(set) var pendingSent = 0
    private(set) var pendingCalls = 0
    private(set) var pendingTokens = 0
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0

    var remaining: Int? {
        guard var balance = limit else { return nil }
        // Never sum provider-controlled counts with unchecked arithmetic.
        for amount in [inputTokens, outputTokens, pendingTokens] {
            guard amount <= balance else { return 0 }
            balance -= amount
        }
        return balance
    }

    var fits: Bool { remaining.map { $0 >= window } ?? true }

    fileprivate mutating func include(_ call: ModelCallRecord) throws {
        func adding(_ amount: Int, to total: Int) throws -> Int {
            guard amount >= 0, amount <= Int.max - total else { throw ExecutionBudgetExceeded() }
            return total + amount
        }
        calls += 1
        let reservation = call.executionTokenReservation
        guard (limit == nil) == (reservation == nil), reservation.map({ $0 > 0 }) != false else {
            throw ExecutionBudgetExceeded()
        }
        let dispatched = call.dispatchedAt != nil
        guard dispatched || call.receivedAt == nil else { throw ExecutionBudgetExceeded() }
        if dispatched { sent += 1 }
        if dispatched, call.receivedAt != nil, let input = call.inputTokens, let output = call.outputTokens {
            inputTokens = try adding(input, to: inputTokens)
            outputTokens = try adding(output, to: outputTokens)
        } else {
            pendingCalls += 1
            if dispatched { pendingSent += 1 }
            if let reservation {
                // A missing response or incomplete receipt cannot refund the
                // window, even on retry. Preserve any larger known charge.
                let held = max(reservation, call.inputTokens ?? 0, call.outputTokens ?? 0)
                pendingTokens = try adding(held, to: pendingTokens)
            }
        }
    }
}

struct CallResult: Sendable {
    let id: UUID
    let output: ModelOutput
}

extension ContextRequest {
    /// Decode the historical charge count with the contract that recorded
    /// it. A policy upgrade must not invalidate settled rows at launch.
    var recordsContinuedPlanning: Bool {
        guard let basis, basis.selectionPolicy == 4 else { return false }
        if let browse = selection?.chatBrowse { return browse.offer.version == 4 }
        return (basis.ordinaryToolsVersion == 2 && basis.agentVersion == 1) ||
            continuingTeam || projectWork != nil || editIntent != nil || selection?.analysisDocuments != nil
    }

    /// Spending still requires the live version in addition to the original
    /// contract. Source, model, action and attempt checks are independent.
    var permitsContinuedPlanning: Bool {
        guard recordsContinuedPlanning, let basis,
              basis.selectionPolicy == AppState.currentInputPolicy else { return false }
        if let browse = selection?.chatBrowse {
            return browse.offer.version == AgentToolOffer.currentVersion
        }
        return basis.ordinaryToolsVersion == nil || basis.defaultTools
    }

    /// The optional limit is part of the serialized selection and its digest.
    /// A legacy, dedicated or disabled grant cannot acquire the new semantics.
    func validateExecutionTokenLimit() throws {
        guard let limit = selection?.executionTokenLimit else {
            guard executionReservationCount == nil else { throw StorageError("Missing task token budget.") }
            return
        }
        guard limit > 0, (executionReservationCount ?? 0) >= 0, let basis, basis.selectionPolicy == 4,
              (basisVersion == 1 && basis.ordinaryToolsVersion == 2 && basis.agentVersion == 1 &&
               permitsDefaultTools) || continuingTeam,
              basis.selectionDigest == (try TaskBasis.fingerprint(selection)) else {
            throw StorageError("Invalid task token budget.")
        }
    }

    /// v4 uses the whole frozen window as its unit of permission. The
    /// unconfigured local and cloud windows follow the corresponding host
    /// defaults. No tokenizer estimate is treated as a provider invoice.
    func executionWindow(modelID: UUID, purpose: ContextPurpose, operationReview: Bool) throws -> Int {
        guard let basis else { throw ObsoleteAttempt() }
        if operationReview {
            guard purpose == .review else { throw ObsoleteAttempt() }
            // The dedicated check runs with this exact context override.
            return OperationReviewRules.inputTokens + OperationReviewRules.outputTokens
        }
        let target = purpose == .review ? basis.reviewer : basis.target
        guard let target, target.id == modelID else { throw ObsoleteAttempt() }
        let window = target.window ?? (target.provider.isLocal ? 65_536 : 32_768)
        guard window > 0 else { throw ExecutionBudgetExceeded() }
        return window
    }
}

extension ServerState {
    func executionTokenUsage(for task: UUID, modelID: UUID, purpose: ContextPurpose,
                             operationReview: Bool = false) throws -> ExecutionTokenUsage {
        guard let pin = context.requests[task], pin.taskID == task else { throw ObsoleteAttempt() }
        let window = try pin.executionWindow(modelID: modelID, purpose: purpose, operationReview: operationReview)
        var usage = ExecutionTokenUsage(limit: pin.selection?.executionTokenLimit, window: window)
        for call in context.calls.values where call.taskID == task {
            try usage.include(call)
        }
        if usage.limit != nil, usage.calls != (pin.executionReservationCount ?? 0) {
            throw StorageError("Incomplete task token ledger.")
        }
        return usage
    }

    /// Run inside the same store transaction as the dispatch stamp. A retry,
    /// amendment, child or reviewer cannot reset the task's available balance.
    private func reserveExecutionTokens(for claim: ClaimedReply, modelID: UUID, purpose: ContextPurpose,
                                        reviewing: ContextPurpose?, operationReview: Bool) throws -> Int? {
        guard let pin = context.requests[claim.run.id], pin.selection?.executionTokenLimit != nil else { return nil }
        try pin.validateExecutionTokenLimit()
        guard pin.permitsContinuedPlanning, pin.attemptID == claim.owner.attemptID,
              pin.taskID == claim.run.id, pin.needsNewApproval != true else { throw ObsoleteAttempt() }
        let usage = try executionTokenUsage(for: pin.taskID, modelID: modelID, purpose: purpose, operationReview: operationReview)
        guard usage.fits, usage.calls < Int.max else { throw ExecutionBudgetExceeded() }
        if pin.continuingTeam, purpose == .review, reviewing == .lookup, !operationReview {
            // This is the first dispatch in a review + lookup pair. It must
            // be possible to afford that pair and the final review + answer,
            // even if another worker just entered the same reviewer.
            guard let target = pin.basis?.target, !target.provider.isLocal,
                  claim.reviewModelID == modelID else { throw ObsoleteAttempt() }
            let answer = try executionTokenUsage(for: pin.taskID, modelID: target.id, purpose: .reply)
            if try answer.needsFinalAnswer(reviewWindow: usage.window) { throw ExecutionBudgetExceeded() }
        }
        if pin.continuingTeam, purpose == .lookup, let remaining = usage.remaining {
            // A sibling may have reserved the same balance since planning.
            // This handoff's own review is already charged. Keep just one
            // further review and answer for the parent, in this transaction.
            guard let target = pin.basis?.target, target.id == modelID else { throw ObsoleteAttempt() }
            let review = try target.provider.isLocal ? 0 : claim.reviewModelID.map {
                try pin.executionWindow(modelID: $0, purpose: .review, operationReview: false)
            } ?? 0
            let afterHandoff = remaining - usage.window
            guard afterHandoff >= usage.window, afterHandoff - usage.window >= review else {
                throw ExecutionBudgetExceeded()
            }
        }
        return usage.window
    }

    private mutating func recordExecutionReservation(_ window: Int?, call: UUID, task: UUID) {
        // All v14 handoffs share this transaction, even without a budget.
        // Never initialize the counter on retry or infer one for old rows.
        if let count = context.requests[task]?.teamCallCount {
            context.requests[task]?.teamCallCount = count >= 0 && count < Int.max ? count + 1 : nil
        }
        guard let window else { return }
        let count = context.requests[task]?.executionReservationCount ?? 0
        context.calls[call]?.executionTokenReservation = window
        context.requests[task]?.executionReservationCount = count + 1
    }

    func attemptID(for task: UUID) -> UUID? {
        if let request = context.requests[task] { return request.attemptID }
        return legacyAttempts?[task] ?? runs.first(where: { $0.id == task })?.weeklySave?.attempt
    }

    var claimableReply: Int? { nextReply(alongside: nil) }

    /// Only the queue's live worker and its still-pending review can release
    /// the foreground slot. The original chat stays reserved meanwhile.
    fileprivate func nextReply(alongside research: AttemptToken?, parked: Set<AttemptToken> = []) -> Int? {
        guard let workspaceID, runs.contains(where: { $0.status == .queued }) else { return nil }
        var parkedChats = Set<UUID>()
        for run in runs where run.status == .running && run.id != research?.taskID {
            guard let review = run.hostReview, review.status == .pending, review.expires > .now,
                  let pin = context.requests[run.id], pin.taskID == run.id, pin.attemptID == review.attempt,
                  pin.scope.workspaceID == workspaceID, pin.scope.chatID == run.chatID,
                  pin.deviceID == review.requester, pin.ordinaryHostOffer?.host == review.executor,
                  parked.contains(AttemptToken(workspaceID: workspaceID, taskID: run.id, attemptID: review.attempt))
            else { return nil }
            parkedChats.insert(run.chatID)
        }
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
            guard !parkedChats.contains(run.chatID) else { continue }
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

    mutating func claimReply(alongside research: AttemptToken? = nil, parked: Set<AttemptToken> = []) throws -> ClaimedReply? {
        guard let workspaceID, let index = nextReply(alongside: research, parked: parked) else { return nil }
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
            // Check the old attempt and its confirmed receipts before
            // replacing the owner. An uncertain action keeps the retry fence.
            if runs[index].status == .queued, context.requests[owner.taskID]?.hostActionAttempt != nil,
               canContinueReviewedHostActions(owner.taskID) {
                context.requests[owner.taskID]?.hostActionAttempt = nil
            }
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
    /// request or MLX has fitted the template. An uncertain handoff stays in the ledger.
    mutating func reserveCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose, modelID: UUID,
                              reviewing: ContextPurpose? = nil, subagent: SubagentDispatch? = nil,
                              operationReview: OperationReviewCall? = nil) throws {
        try Task.checkCancellation()
        guard context.calls[id] == nil else { throw ObsoleteAttempt() }
        // If the executor, reviewer or authority changed after the user
        // requested a retry, claimReply deliberately retains the old marker.
        // It must fence every destination, including a direct final answer.
        if let prior = context.requests[claim.run.id]?.hostActionAttempt, prior != claim.owner.attemptID {
            throw ApprovalExpired(StorageError("The earlier host action could not be verified. Review the task."))
        }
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
            guard subagent == nil, (operation == .lookup && currentChat) || operation == .reply,
                  (purpose == .review && reviewing != nil && modelID == claim.reviewModelID) ||
                    (reviewing == nil && modelID == claim.run.modelID)
            else { throw StorageError(ChatBrowseAccess.notice) }
            // Only the subscription reader separates navigation from its
            // final handoff. It still permits exactly one final answer.
            if currentChat && purpose == .reply {
                guard !context.calls.values.contains(where: { $0.taskID == pin.taskID && $0.purpose == .reply })
                else { throw StorageError(ChatBrowseAccess.notice) }
            } else if !pin.permitsContinuedPlanning {
                let limit = LookupLimits.callsPerRun + (purpose == .lookup ? 0 : 1)
                guard context.calls.values.lazy.filter({ $0.taskID == pin.taskID && $0.purpose == purpose }).count < limit
                else { throw StorageError(ChatBrowseAccess.notice) }
            }
        }
        if let pin = context.requests[claim.run.id], let offer = pin.ordinaryHostOffer,
           (reviewing ?? purpose) == .reply, subagent == nil {
            guard let access = AgentToolAccess(ordinary: offer), offer == agentToolOffer(for: pin.deviceID),
                  (purpose == .review && reviewing == .reply && modelID == claim.reviewModelID) ||
                    (purpose == .reply && reviewing == nil && modelID == claim.run.modelID)
            else { throw StorageError("This task’s tool approval has ended.") }
            if let limit = access.stepLimit {
                let used = context.calls.values.lazy.filter { $0.taskID == pin.taskID && $0.purpose == purpose }.count
                guard used <= limit + (purpose == .review ? LookupLimits.callsPerRun : 0)
                else { throw StorageError("The one-message tool budget was reached.") }
            }
        }
        if let tools = context.requests[claim.run.id]?.selection?.agentTools {
            let reviewingTool = purpose == .review && reviewing == .reply && modelID == claim.reviewModelID
            guard tools.validToolVersion, subagent == nil, reviewingTool || (purpose == .reply && reviewing == nil && modelID == claim.run.modelID)
            else { throw StorageError("The one-message tool budget was reached.") }
            if let limit = tools.maxSteps,
               context.calls.values.lazy.filter({ $0.taskID == claim.run.id && $0.purpose == purpose }).count > limit {
                throw StorageError("The one-message tool budget was reached.")
            }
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
        if operationReview != nil {
            guard purpose == .review, reviewing == nil, subagent == nil else { throw ObsoleteAttempt() }
        }
        let reservation = try reserveExecutionTokens(for: claim, modelID: modelID, purpose: purpose,
                                                     reviewing: reviewing, operationReview: operationReview != nil)
        if context.requests[claim.run.id]?.selection?.delivery != nil {
            try reserveInlineCall(id, for: claim, purpose: purpose, modelID: modelID,
                                  reviewing: reviewing, dispatch: subagent)
            return
        }
        if let subagent {
            try reserveSubagentCall(id, for: claim, purpose: purpose, modelID: modelID,
                                    reviewing: reviewing, dispatch: subagent)
            recordExecutionReservation(reservation, call: id, task: claim.run.id)
            return
        }
        if purpose == .lookup {
            let spent = consumedLookups(for: claim.run.id)
            guard var pin = context.requests[claim.run.id], LookupLimits.permitsCall(after: spent),
                  modelID == pin.modelID, pin.needsNewApproval != true, pin.selection?.limitedToMessage != true,
                  pin.permitsContinuedPlanning || spent < LookupLimits.callsPerRun,
                  pin.basis?.defaultTools == true || pin.selection?.lookup == true || app.models.contains(where: { $0.id == modelID && $0.kind.isLocal })
            else { throw StorageError("Lookup permission expired or the approved budget was reached.") }
            pin.lookupCount = spent + 1
            context.requests[claim.run.id] = pin
        }
        context.calls[id] = .init(owner: claim.owner, purpose: purpose, modelID: modelID)
        recordExecutionReservation(reservation, call: id, task: claim.run.id)
        if let operationReview { context.calls[id]?.bindReview(operationReview) }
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
        if let usage = result.output.providerUsage, let row = context.calls[result.id] {
            let accepted = taskUsage(usage, for: row)
            context.calls[result.id]?.providerUsage = accepted
        }
        if context.requests[owner.taskID]?.selection?.delivery != nil, let row = context.calls[result.id],
           row.purpose == .lookup {
            // Match the worker's whole-frame parser. Planning and coordination
            // still use the original closed decision envelope.
            let fields = try? (row.subagent?.id != nil
                ? SubagentProtocol.object(result.output.text, byteLimit: nil)
                : SubagentProtocol.object(result.output.text))
            context.calls[result.id]?.inlineResultDigest = fields.flatMap { try? TaskBasis.fingerprint($0) }
        }
        if context.requests[owner.taskID]?.continuingTeam == true,
           let row = context.calls[result.id], row.purpose == .lookup, row.subagent?.id != nil {
            context.calls[result.id]?.teamResultDigest = try? TaskBasis.fingerprint(
                SubagentProtocol.object(result.output.text, byteLimit: nil))
        }
        if let row = context.calls[result.id], row.purpose == .lookup, row.subagent?.researchSource != nil {
            // Invalid JSON and rejected proposals still cost a call. Only a
            // well-formed selection can establish a new research phase.
            if row.subagent?.researchSource == 0 {
                context.calls[result.id]?.researchResultDigest = try? HomeComparison(result.output.text).receipt
            } else if row.subagent?.id != nil, let source = row.subagent?.researchSource, (1...2).contains(source) {
                context.calls[result.id]?.researchResultDigest = try? TaskBasis.fingerprint(
                    SubagentProtocol.object(result.output.text, byteLimit: nil))
            }
        }
        return true
    }

    mutating func receiveUsage(_ id: UUID, for owner: AttemptToken, inputTokens: Int?,
                               outputTokens: Int?, networkBytes: Int) -> Bool {
        let input = inputTokens ?? 0
        let output = outputTokens ?? 0
        guard workspaceID == owner.workspaceID, var record = context.calls[id],
              record.taskID == owner.taskID, record.attemptID == owner.attemptID,
              record.dispatchedAt != nil, record.receivedAt == nil,
              // Malformed usage must neither crash the ledger nor release a
              // pending reservation. Never adopt the associated model answer.
              input >= 0, output >= 0, networkBytes >= 0, input <= Int.max - output,
              app.metrics.requests < Int.max, app.metrics.inputTokens <= Int.max - input,
              app.metrics.outputTokens <= Int.max - output,
              app.metrics.networkBytes <= Int.max - networkBytes else { return false }
        record.receivedAt = .now
        record.inputTokens = inputTokens
        record.outputTokens = outputTokens
        record.networkBytes = networkBytes
        context.calls[id] = record
        context.replyRevision = app.revision + 1
        app.metrics.requests += 1
        app.metrics.inputTokens += input
        app.metrics.outputTokens += output
        app.metrics.networkBytes += networkBytes
        return true
    }

    mutating func completeReply(_ claim: ClaimedReply, model: ModelProfile, result: CallResult,
                                trace: ContextTrace, history: [ModelMessage] = [], prepared: PreparedReply? = nil) throws {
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
        let answerInput = result.output.inputTokens ?? 0
        guard saved.inputTokens <= Int.max - answerInput else { throw ObsoleteAttempt() }
        saved.inputTokens += answerInput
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
    func claimQueuedReply(alongside research: AttemptToken? = nil, parked: Set<AttemptToken> = []) throws -> ClaimedReply? {
        let current = snapshot()
        guard current.nextReply(alongside: research, parked: parked) != nil else { return nil }
        return try update { try $0.claimReply(alongside: research, parked: parked) }
    }
}
