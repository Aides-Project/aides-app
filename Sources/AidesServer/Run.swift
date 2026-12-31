import AidesCore
import Foundation

/// A single accepted user turn. Text lives exclusively in the chat. The private
/// request owns the current attempt and the complete, frozen authorization.
struct Run: Codable, Identifiable, Sendable {
    enum Authority: Codable, Equatable, Sendable {
        case historic
        case revision(cutoff: Int)
        case frozen(cutoff: Int)

        init(_ request: ContextRequest?) {
            guard let request else { self = .historic; return }
            self = request.basis == nil ? .revision(cutoff: request.cutoff) : .frozen(cutoff: request.cutoff)
        }
    }

    let id: UUID
    let chatID: UUID
    let inputMessageID: UUID
    let inputDigest: String
    let authority: Authority
    let operationSeal: String?
    /// Independent of the existing check/report capability. Nil on old runs.
    var editSeal: String?
    var weeklySave: WeeklyReportProjectSave?
    var weeklyWriteVerified: Bool?
    var projectEditAccessNeeded: Bool?
    var editInquiry: ProjectEditInquiry?
    /// A remote submission ID is a retry key, never a client-chosen message or run ID.
    var submissionID: UUID?
    var submissionDigest: String?
    /// Set only by the host when accepting an Area handoff.
    var handoffID: UUID?
    var handoffDigest: String?
    var modelID: UUID?
    var approvedCloud: Bool
    var cloudCredentialRevision: Int?
    var cloudPreferenceRevision: Int?
    var status: WorkStatus = .queued
    var error: String?
    var hadComponentReview: Bool?
    var hostReview: HostActionRecord?
    var hostActionHistory: [HostActionRecord]?
    let createdAt: Date
    var updatedAt: Date

    init(chatID: UUID, input: Message, modelID: UUID?, authority: Authority = .historic,
         approvedCloud: Bool = false, now: Date = .now, id: UUID = UUID(), operationSeal: String? = nil) {
        self.id = id
        self.chatID = chatID
        self.inputMessageID = input.id
        self.inputDigest = LocalImport.digest(Data(input.text.utf8))
        self.modelID = modelID
        self.authority = authority
        self.operationSeal = operationSeal
        self.approvedCloud = approvedCloud
        self.createdAt = now
        self.updatedAt = now
    }

    func matches(_ message: Message) -> Bool {
        message.id == inputMessageID && message.role == .user &&
            LocalImport.digest(Data(message.text.utf8)) == inputDigest
    }

    func checkAuthority(_ request: ContextRequest?) throws {
        if let weeklySave {
            guard request == nil else { throw ProjectIO.changed }
            return try weeklySave.check(self)
        }
        guard handoffDigest == request?.handoffDigest, (handoffID == nil) == (handoffDigest == nil),
              operationSeal == (try request?.projectWork.map { try TaskBasis.fingerprint($0) }),
              editSeal == (try request?.editIntent.map { try TaskBasis.fingerprint($0) }),
              authority == Authority(request) else { throw StorageError("The original run authorization is missing or changed.") }
        guard let request else { return }
        try request.validateFormat()
        if let research = request.homeResearch {
            guard let submissionID, submissionDigest == research.digest,
                  inputMessageID == ChatSubmission.messageID(device: request.deviceID, chat: chatID, request: submissionID) else {
                throw StorageError("The original research submission changed.")
            }
        }
        try request.editIntent?.checkSource(request, run: self)
        guard request.origin == inputMessageID, request.taskID == id, request.scope.chatID == chatID,
              request.modelID == modelID else { throw StorageError("The run does not match its original request.") }
    }

    /// Resolve before constructing any provider input, even for pre-context turns.
    func acceptedInput(in chat: Chat, request: ContextRequest?) throws -> (message: Message, index: Int) {
        try checkAuthority(request)
        guard chat.id == chatID,
              let index = chat.messages.firstIndex(where: { $0.id == inputMessageID }),
              matches(chat.messages[index]),
              !chat.messages.dropFirst(index + 1).contains(where: { $0.id == inputMessageID }) else {
            throw StorageError("The original user message is unavailable or changed.")
        }
        let message = chat.messages[index]
        if let basis = request?.basis, try TaskBasis.fingerprint(message) != basis.originDigest {
            throw StorageError("The original message fingerprint changed.")
        }
        return (message, index)
    }
}

extension Run {
    // A typed failure may end the stream before a ModelOutput exists.
    // Preserve that fact without inventing either a report or usage.
    static let researchResponseFailed = "researchResponseFailed"

    var projectEditHistory: UUID? { status == .completed ? editInquiry?.source : nil }

    // A weekly save has its own authorization. Ordinary historic replies
    // predate the request that would prove which sources were approved.
    var requiresFreshSelection: Bool {
        status == .waiting && authority == .historic && weeklySave == nil
    }

    func summary() -> RunSummary {
        var result = RunSummary(replyID: id, chat: chatID, input: inputMessageID, model: modelID,
                   created: createdAt, updated: updatedAt, status: status)
        let hasDetails = hadComponentReview == true || operationSeal != nil ||
            (status == .waiting && ["componentApproval", "componentUnknown"].contains(error))
        result.hasOperations = hasDetails || editSeal != nil ? true : nil
        if editSeal != nil {
            result.hasOperationDetails = hasDetails ? true : nil
            result.projectEditReview = status == .waiting && error == "projectEditApproval"
            if status == .waiting, let error, let issue = ProjectEditPlanningIssue(rawValue: error) {
                result.error = issue.rawValue
            }
        }
        if status == .failed, error == RunSummary.reselectForNewMessage {
            result.error = RunSummary.reselectForNewMessage
        }
        if requiresFreshSelection { result.requestFreshSelection() }
        if status == .waiting || status == .failed, let hostReview {
            switch hostReview.status {
            case .unknown, .dispatching: result.hostRecovery = .resultUnknown
            case .expired where hostActionHistory?.contains(where: { $0.resultDigest != nil }) != true:
                result.hostRecovery = .approvalExpired
            default:
                if let saved = hostReview.resultDigest == nil
                    ? hostActionHistory?.last(where: { $0.resultDigest != nil }) : hostReview {
                    result.hostRecovery = .receiptSaved
                    result.hostExitCode = saved.exitCode
                }
            }
        }
        if weeklySave != nil && status == .failed {
            result.error = "Save could not be verified. Check the destination before trying again."
        }
        result.projectEditAccessNeeded = projectEditAccessNeeded
        result.projectEditHistory = projectEditHistory
        return result
    }
}

extension ServerState {
    struct ResearchDelivery {
        var requestsSent = 0
        var pending = false
    }

    /// Report facts about this attempt even after revocation. A local review
    /// has its own receipt and never counts as a cloud request.
    func researchDelivery(_ task: UUID, checks: [ModelCallRecord]? = nil) -> ResearchDelivery {
        var delivery = ResearchDelivery()
        guard let pin = context.requests[task], let grant = pin.homeResearch,
              let attempt = pin.attemptID else { return delivery }
        if grant.subagents?.supportsChecks == true {
            // The planning call and independent checks both have assignments.
            let rows = checks ?? context.calls.values.filter { $0.taskID == task }
            for call in rows where call.taskID == task && call.attemptID == attempt &&
                call.modelID == pin.modelID && call.purpose == .lookup && call.subagent != nil &&
                call.dispatchedAt != nil {
                delivery.requestsSent += 1
                if call.receivedAt == nil { delivery.pending = true }
            }
        }
        if let id = grant.replyCallID, let call = context.calls[id],
           call.taskID == task, call.attemptID == attempt, call.modelID == pin.modelID,
           call.purpose == .reply, call.dispatchedAt != nil {
            delivery.requestsSent += 1
            // Once synthesis begins its own receipt takes precedence over
            // an abandoned child whose provider may never respond.
            delivery.pending = call.receivedAt == nil
        }
        return delivery
    }

    func researchFailureReason(for run: Run, delivery: ResearchDelivery? = nil) -> ProgressReason? {
        guard run.status == .failed || run.status == .waiting,
              context.requests[run.id]?.homeResearch != nil else { return nil }
        if run.error != Run.researchResponseFailed, (delivery ?? researchDelivery(run.id)).pending {
            return .deliveryUnknown
        }
        return run.status == .failed ? .unavailable : .interrupted
    }

    func runSummary(_ run: Run) -> RunSummary {
        var summary = run.summary()
        projectReviewedContinuation(&summary)
        if run.status == .running, let pin = context.requests[run.id],
           let offer = pin.ordinaryHostOffer, offer == agentToolOffer(for: pin.deviceID) {
            summary.agentActionReview = true
        }
        if context.requests[run.id]?.selection?.chatBrowse != nil { summary.chatBrowse = true }
        if let tools = context.requests[run.id]?.selection?.agentTools {
            summary.agentWeb = tools.web
            summary.agentTerminal = tools.terminal
        }
        if let reason = researchFailureReason(for: run) {
            summary.error = reason == .deliveryUnknown ? RunSummary.researchOutcomeUnknown : RunSummary.researchNoReport
        }
        return summary
    }

    /// Only the current host can say that a waiting reply with a stored
    /// action receipt can be continued. Never replay this hint from a patch.
    func projectReviewedContinuation(_ summary: inout RunSummary, event: TaskProgress? = nil) {
        guard summary.hostRecovery == .receiptSaved, summary.status == .waiting,
              summary.reselectForNewMessage != true, summary.hasOperations != true,
              let pin = context.requests[summary.id], pin.hostActionAttempt != nil,
              pin.attemptID == pin.hostActionAttempt, pin.homeResearch == nil,
              event == nil || (event?.attemptID == pin.attemptID && event?.workspaceID == workspaceID),
              runs.contains(where: { $0.id == summary.id && $0.status == .waiting &&
                  $0.chatID == summary.chatID && $0.inputMessageID == summary.inputMessageID &&
                  $0.modelID == summary.modelID && $0.hostReview?.attempt == pin.attemptID }),
              !retryRequiresNewMessage(summary.id) else { return }
        summary.reselectForNewMessage = false
    }

    /// Rebuild this hint for the visible answer. A journal entry alone can
    /// outlive its permissions, and an empty progress row proves nothing.
    func projectedNoSubtasks(_ task: RunSummary, in chat: Chat, original: Message, answer: Message) -> Bool? {
        guard task.status == .completed, task.isChatReply, chat.archivedAt == nil, task.chatID == chat.id,
              answer.role == .assistant, answer.id == task.id, answer.handoff == nil,
              let turn = answer.turnIdentity, turn.taskID == task.id, turn.chatID == chat.id,
              turn.originMessageID == task.inputMessageID, turn.workspaceID == workspaceID,
              let pin = context.requests[task.id], pin.continuingTeam, pin.modelID == task.modelID,
              pin.attemptID == turn.attemptID, original.privateReplyExpiry == nil,
              original.text.utf8.elementsEqual(answer.text.utf8),
              confirmedNoSubtasksDispatched(task.id) == true else { return nil }
        return true
    }
}

extension RunSummary {
    fileprivate mutating func requestFreshSelection() {
        reselectForNewMessage = true
        error = Self.reselectModelAndSources
    }

    /// A provider failure or an imported title may contain arbitrary data.
    /// Only send stable UI strings when projecting an old journal or a new Run.
    fileprivate init(replyID: UUID, chat: UUID, input: UUID, model: UUID?,
                     created: Date, updated: Date, status: WorkStatus) {
        self.init(title: "Reply", chatID: chat, modelID: model, now: created, id: replyID, inputMessageID: input)
        self.status = status
        updatedAt = updated
        error = switch status {
        case .waiting: "Review the interruption before retrying."
        case .failed: "The reply failed. Check the model and try again."
        default: nil
        }
    }

    func projected(for event: TaskProgress) -> RunSummary? {
        guard isChatReply, event.taskID == id, event.chatID == chatID, status == event.status,
              inputMessageID == nil || inputMessageID == event.originMessageID else { return nil }
        var result = RunSummary(replyID: id, chat: event.chatID, input: event.originMessageID, model: modelID,
                          created: createdAt, updated: updatedAt, status: status)
        if !status.isTerminal { result.followUpAttemptID = event.attemptID }
        result.hasOperations = hasOperations
        result.hostRecovery = hostRecovery
        result.hostExitCode = hostExitCode
        result.hasOperationDetails = hasOperationDetails
        result.projectEditReview = projectEditReview
        if let issue = projectEditPlanningIssue { result.error = issue.rawValue }
        if let researchFailure { result.error = researchFailure }
        if status == .failed, error == Self.reselectForNewMessage { result.error = Self.reselectForNewMessage }
        if status == .waiting, reselectForNewMessage == true { result.requestFreshSelection() }
        if modelID == nil, projectEditReview == false, status == .failed,
           error == "Save could not be verified. Check the destination before trying again." {
            result.error = error
        }
        result.projectEditAccessNeeded = projectEditAccessNeeded
        result.projectEditHistory = projectEditHistory
        return result
    }
}
