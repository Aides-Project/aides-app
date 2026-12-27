import AidesCore
import Foundation
import Vapor

/// A changed generation invalidates an unsent proposal, not the attempt or
/// its receipts. Queue entries and display-only changes never participate.
struct SteeringChanged: Error {}
struct SteeringLimit: Error {}

struct SteeringSnapshot: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        let id: UUID
        let device: UUID
        let sequence: Int
        let text: String
        let direct: String
        let cloudModel: TaskBasis.Model?
        let cloudPreferenceRevision: Int?
    }

    private(set) var entries: [Entry] = []
    private(set) var noLookup = false
    private(set) var readOnly = false
    var sequence: Int { entries.last?.sequence ?? 0 }

    init(_ additions: [RunFollowUp]? = nil) {
        guard let additions else { return }
        for item in additions where item.display.mode == .steer && item.independentQuestion != true {
            let update = item.display
            guard update.status == .received || update.status == .applied else { continue }
            // A supplement is never permission. Preserve every previous
            // restriction, including on attempt recovery and approval resume.
            let direct = update.text.replacingOccurrences(
                of: #"(?m)^[ \t]*>.*$|\x60[^\x60]*\x60|“[^”]*”|「[^」]*」|‘[^’]*’|"[^"]*""#,
                with: " ", options: .regularExpression)
            entries.append(.init(id: update.id, device: item.deviceID, sequence: update.sequence,
                                 text: update.text, direct: direct, cloudModel: item.cloudModel,
                                 cloudPreferenceRevision: item.cloudPreferenceRevision))
            let limits = ReadConditions(direct, operations: [])
            noLookup = noLookup || limits.forbidden
            readOnly = readOnly || noLookup || limits.readOnly || direct.range(
                of: #"(?:不要|别|不再|不许|禁止|勿)(?:再)?(?:写|改|删|发|建|创建|保存|执行)|\b(?:no (?:writes?|edits?|changes?)|(?:do not|don['’]t|never|without) (?:save|delete|send|create|edit|run))\b"#,
                options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    func blocks(_ action: ProjectAction) -> Bool {
        noLookup || (readOnly && !action.retryableRead)
    }

    func validateDevices(in state: ServerState) throws {
        for id in Set(entries.map(\.device)) { try state.requirePairedDevice(id) }
    }
}

extension ContextRequest {
    var steering: SteeringSnapshot { SteeringSnapshot(followUps) }
}

extension ServerState {
    /// Use only at a *new* handoff. Never reject an already-issued
    /// operation's receipt merely because the user has since narrowed scope.
    func checkSteering(_ id: UUID, before action: ProjectAction) throws {
        guard let current = context.requests[id]?.steering else { throw ObsoleteAttempt() }
        try current.validateDevices(in: self)
        if current.blocks(action) { throw SteeringChanged() }
    }

    func checkEditSteering(_ id: UUID, planned: SteeringSnapshot? = nil) throws {
        guard let current = context.requests[id]?.steering else { return } // Independent weekly save.
        try current.validateDevices(in: self)
        guard !current.readOnly, planned == nil || current == planned else { throw SteeringChanged() }
    }

    /// A document or tool cannot confer permission to send a supplement.
    /// Keep untrusted generated arguments on the host for steered tasks.
    func checkComponentSteering(_ request: ContextRequest, operation: CJ) throws {
        let live = context.requests[request.taskID]?.steering ?? .init()
        guard live.sequence > 0 || request.steering.sequence > 0 else { return }
        guard live == request.steering else { throw SteeringChanged() }
        try live.validateDevices(in: self)
        let effects = Set(operation["effects"]?.strings ?? [])
        guard !live.noLookup, !effects.isEmpty, !effects.contains("outbound"),
              operation["connection"] == nil,
              let execution = operation["execution"],
              let adapter = execution["adapter"]?.text, ["storage", "javascript"].contains(adapter),
              !live.readOnly || (effects == ["read"] && execution["proposes"] == nil)
        else { throw ComponentAdapterError.denied }
    }

    // Uncertain handoffs count. Neither a new attempt nor a follow-up
    // creates fresh slots for a steered task.
    func hasReplySlot(_ id: UUID, reserving: Int = 0) -> Bool {
        var used = reserving
        for call in context.calls.values where call.taskID == id && call.purpose == .reply {
            used += 1
            if used >= OperationLimits.replies { return false }
        }
        return true
    }

    /// Called by admission inside the same transaction that records the
    /// supplement. Do not resume an unknown delivery or an expired grant.
    mutating func reviewSteering(at index: Int) throws {
        let run = runs[index]
        guard let request = context.requests[run.id], request.steering.sequence > 0 else {
            throw ObsoleteAttempt()
        }
        let unsentQuestion = request.pendingQuestion.map { $0.sideDispatchID == nil } ?? false
        guard hasReplySlot(run.id, reserving: unsentQuestion ? 1 : 0) else {
            throw Abort(.conflict, reason: "The last reply is in progress. Queue this message or send it after the task finishes.")
        }
        let pendingApproval = ["ask", "manual", "reviewSuggested", "reviewUnavailable", "componentApproval",
                               "projectEditApproval"].contains(run.error ?? "")
        if let latest = request.followUps?.last?.display, let progress = latest.progress,
           progress.taskID == run.id, let answer = progress.answer(to: latest.text, approval: pendingApproval) {
            context.requests[run.id]?.followUps?[latest.sequence - 1].display.answer = answer
        } else if let items = request.followUps, let latest = items.last, latest.questionText != nil {
            guard !request.hasQuestion, latest.display.status == .received,
                  !items.dropLast().contains(where: {
                      $0.display.mode == .steer && $0.display.status == .received
                  }) || hasReplySlot(run.id, reserving: 1) else {
                throw Abort(.conflict, reason: "Queue the separate question or send it when this task finishes.")
            }
            context.requests[run.id]?.followUps?[latest.display.sequence - 1].independentQuestion = true
            return
        }
        guard run.status == .waiting, request.needsNewApproval != true,
              request.steering.readOnly, pendingApproval else { return }
        context.requests[run.id]?.editWaitID = nil
        transitionRun(at: index, to: .queued)
        runs[index].error = nil
        runs[index].updatedAt = .now
        context.replyRevision = app.revision + 1
    }

    /// Acknowledge exactly the ordered prefix actually handed to the model.
    /// The interim answer is a host observation, never a draft or tool output.
    mutating func applySteering(_ snapshot: SteeringSnapshot, to id: UUID) throws {
        guard snapshot.sequence > 0 else { return }
        guard let request = context.requests[id], request.steering == snapshot,
              var items = request.followUps else { throw SteeringChanged() }
        try snapshot.validateDevices(in: self)
        var changed = false
        for i in items.indices where items[i].display.mode == .steer && items[i].independentQuestion != true && items[i].display.status == .received {
            let item = items[i].display
            items[i].display.continued = item.sequence == snapshot.sequence ? true : nil
            changed = true
        }
        guard changed else { return }
        context.requests[id]?.followUps = items
        try markSteering(id, through: snapshot.sequence, as: .applied)
        revise()
    }
}

private extension TaskProgress {
    func answer(to text: String, approval: Bool) -> String? {
        guard text.range(of: #"进度|到哪|哪一步|完成了?吗|怎么样了|还(?:剩|要)|\b(?:progress|status|how far|how much (?:is )?left|where are (?:we|you)|what(?:'s| is) left|are you done)\b"#,
                         options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let zh = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        switch phase {
        case .queued: return zh ? "你发来消息时，任务还在排队。" : "The task was queued when you asked."
        case .waiting:
            if approval { return zh ? "你发来消息时，任务正在等待批准。" : "The task was waiting for approval when you asked." }
            return zh ? "你发来消息时，任务正在等待恢复。" : "The task was waiting to resume when you asked."
        case .ready: return zh ? "正在准备最终回复。" : "Preparing the final reply."
        default:
            if verified == 0 && missing == 0 {
                return zh ? "任务已启动，还没有核验结果。" : "The task has started. No results have been verified yet."
            }
            return zh ? "你发来消息时已核验 \(verified) 项，尚缺 \(missing) 项。"
                : "When you asked, \(verified) items were verified and \(missing) were still missing."
        }
    }
}
