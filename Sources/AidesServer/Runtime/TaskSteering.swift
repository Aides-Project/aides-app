import AidesCore
import Foundation
import Vapor

/// A changed generation invalidates an unsent proposal, not the attempt or
/// its receipts. Queue entries and display-only changes never participate.
struct SteeringChanged: Error {}
struct SteeringLimit: Error {}

extension RunFollowUp {
    // An immediate ledger answer is a receipt, not a model instruction.
    // Never infer this from a non-empty answer alone: a question can also
    // carry new restrictions or an amendment to the original task.
    var hostProgressOnly: Bool {
        guard display.status == .applied, display.continued == nil, let progress = answeredProgress else { return false }
        return progress.change == nil || repeatsOriginal == true
    }

    // Strip only an entire leading question answered on this run. A phrase
    // inside a quotation or preceded by another instruction is not enough.
    var answeredProgress: (question: String, change: String?)? {
        guard display.answer != nil, display.progress?.taskID == display.taskID else { return nil }
        return progressRequest
    }

    // Admission and replay must agree on both the subject and the remaining
    // instruction before the host can substitute a live ledger receipt.
    fileprivate var progressRequest: (question: String, change: String?)? {
        guard display.mode == .steer, questionDelivery == nil else { return nil }
        if TaskProgress.onlyProgress(display.text) { return (display.text, nil) }
        guard let parts = splitQuestion(forProgress: true), TaskProgress.onlyProgress(parts.question) else { return nil }
        return parts
    }
}

struct SteeringSnapshot: Sendable, Equatable {
    struct Entry: Sendable, Equatable, Encodable {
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
    private(set) var excludesHistory = false
    var sequence: Int { entries.last?.sequence ?? 0 }

    init(_ additions: [RunFollowUp]? = nil, report: String? = nil) {
        guard let additions else { return }
        for item in additions where item.display.mode == .steer && !item.hostProgressOnly {
            let update = item.display
            // An invalid side answer never revokes a constraint on the main task.
            guard update.status == .received || update.status == .applied ||
                    (item.independentQuestion == true && update.status == .unapplied),
                  let text = item.steeringText else { continue }
            let direct = RecallPolicy.direct(text)
            entries.append(.init(id: update.id, device: item.deviceID, sequence: update.sequence,
                                 text: text, direct: direct, cloudModel: item.cloudModel,
                                 cloudPreferenceRevision: item.cloudPreferenceRevision))
            let limits = Self.restrictions(direct)
            // A combined answer may reuse already verified evidence, but
            // cannot reopen lookup or authorize another action on recovery.
            noLookup = noLookup || limits.noLookup || item.questionDelivery == .combined
            readOnly = readOnly || noLookup || limits.readOnly
            excludesHistory = excludesHistory || limits.excludesHistory
            // The structured operation authorizes one fixed report name.
            // A different or ambiguous destination can only narrow the work.
            // Neither a pending approval nor a new request may retarget it.
            if let report, Self.changesReport(text, report: report) { readOnly = true }
        }
    }

    private static func changesReport(_ text: String, report: String) -> Bool {
        guard text.lowercased().contains(".md") else { return false }
        let marker = "\u{fffc}"
        let marked = !text.contains(marker)
        let direct = RecallPolicy.direct(text, preservingNames: true, quoteMarker: marked ? marker : " ")
        // A proposed destination need not itself be a legal project name.
        // Ignore another name only in a separate, unambiguous reference
        // clause accompanying an explicit instruction to keep this target.
        let clauses = direct.replacingOccurrences(of: #"\.(?=\s|$)"#, with: "\n", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: "。；;，,\n"))
            .compactMap { value -> String? in
                // A quoted, unspaced example may resemble a filename.
                let clause = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = clause.components(separatedBy: marker)
                if marked, parts.count == 3, parts[2].isEmpty,
                   parts[0].wholeMatch(of: #/(?:例句|引文|示例|example|quote)\s*(?:是|[：:])\s*/#.ignoresCase()) != nil { return nil }
                return marked ? clause.replacingOccurrences(of: marker, with: " ").trimmingCharacters(in: .whitespaces) : clause
            }
        func keepsReport(_ clause: String) -> Bool {
            guard let command = clause.prefixMatch(of: #/(?:keep\s+(?:the name\s+)?|(?:请)?保留\s*)/#.ignoresCase()) else { return false }
            return clause[command.range.upperBound...] == report
        }
        let keep = clauses.contains(where: keepsReport)
        for clause in clauses where !keepsReport(clause) {
            if keep, clause.wholeMatch(of: #/(?:refer\s+to\s+|(?:请)?参考\s*)[\p{L}\p{N}_-]+\.md/#.ignoresCase()) != nil { continue }
            if clause.matches(of: #/[\p{L}\p{N}_./\\-]+\.[mM][dD](?![A-Za-z0-9_-])/#)
                .contains(where: { $0.output != report }) { return true }
        }
        return false
    }

    /// Only direct clauses narrow a task. The initial signed basis and
    /// earlier restrictions remain in force even if a later update disagrees.
    static func restrictions(_ direct: String) -> (noLookup: Bool, readOnly: Bool, excludesHistory: Bool) {
        let limits = ReadConditions(direct, operations: [])
        let scope = LookupScope(direct)
        let excludesHistory = scope == .messageOnly || RecallPolicy(direct).excludesHistory || TurnOmission(direct) != nil
        let noLookup = limits.forbidden || !scope.canDiscover || excludesHistory || ReadConditions.reuseOnly(direct)
        let readOnly = noLookup || limits.readOnly || direct.range(
            of: #"(?:不要|别|不再|不许|禁止|勿)(?:再)?(?:写|改|删|发|建|创建|保存|执行)|\b(?:no (?:writes?|edits?|changes?)|(?:do not|don['’]t|never|without) (?:save|delete|send|create|edit|run))\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        return (noLookup, readOnly, excludesHistory)
    }

    /// Approvals bind exactly the supplementary user instructions used in
    /// the plan. A queue entry or an answered status check changes neither.
    func editStamp() throws -> String? {
        entries.isEmpty ? nil : try TaskBasis.fingerprint(entries)
    }

    func blocks(_ action: ProjectAction) -> Bool {
        noLookup || (readOnly && !action.retryableRead)
    }

    func validateDevices(in state: ServerState) throws {
        for id in Set(entries.map(\.device)) { try state.requirePairedDevice(id) }
    }
}

extension ContextRequest {
    var steering: SteeringSnapshot { SteeringSnapshot(followUps, report: projectWork?.intent.report) }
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

    /// A crash can leave the task waiting even after a decision or dispatch
    /// was saved. Inspect only that review under the journal lease. Opening
    /// the actual results panel, not a progress question, reconciles it.
    func waitingProjectEdit(for entry: RunFollowUp, directory: URL) -> ProjectEditBatch? {
        let run = entry.display.taskID
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: directory))
        guard let scope = try? ProjectEditResultScope(run: run, device: entry.deviceID, state: self, gateway: gateway),
              scope.grant.remoteSelection == nil, let id = try? waitingEditID(run),
              let batch = try? ProjectEditJournal.access(directory: directory, workspace: scope.grant.workspace,
                  create: false, { try $0.progressBatch(id, project: scope.grant.project) }),
              batch.action == .apply, scope.contains(batch),
              batch.selected != nil || scope.permitsReview(batch, state: self) else { return nil }
        return batch
    }

    private func editProgress(_ question: String, batch: ProjectEditBatch?) -> String {
        let zh = question.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let check = zh ? "请打开“文件改动”核对。" : " Open File changes to check."
        let uncertain = (zh ? "目前无法确认修改结果。" : "The edit outcome is unknown.") + check
        guard let batch else { return uncertain }
        guard let selected = batch.selected else {
            return (zh ? "文件改动正在等待批准。" : "The changes are waiting for approval.") + check
        }
        guard !selected.isEmpty else {
            return (zh ? "这批文件改动已被拒绝。" : "These changes were declined.") + check
        }
        let ids = Set(selected)
        let states = batch.plan.items.filter { ids.contains($0.id) }.map(\.status)
        guard states.count == selected.count, !states.contains(.unknown) else { return uncertain }
        if states.contains(.dispatched) {
            return (zh ? "修改请求已发出，结果尚未核验。" : "An edit was dispatched. The result is not yet verified.") + check
        }
        if states.contains(.failed) || states.contains(.conflict) {
            return (zh ? "有文件改动失败或发生冲突。" : "An edit failed or conflicted with another change.") + check
        }
        if states.contains(.pending) {
            return (zh ? "文件改动已批准，结果尚未核验。" : "The changes were approved. Results are not yet verified.") + check
        }
        guard states.allSatisfy({ $0 == .verified }) else { return uncertain }
        return (zh ? "获批的文件改动已核验。" : "The approved changes have been verified.") + check
    }

    /// Called by admission inside the same transaction that records the
    /// supplement. Do not resume an unknown delivery or an expired grant.
    mutating func reviewSteering(at index: Int, edit: ProjectEditBatch?) throws {
        let run = runs[index]
        guard var request = context.requests[run.id], var latest = request.followUps?.last,
              latest.display.mode == .steer, latest.display.status == .received else { throw ObsoleteAttempt() }
        let pendingApproval = ["ask", "manual", "reviewSuggested", "reviewUnavailable", "componentApproval",
                               "projectEditApproval"].contains(run.error ?? "")
        if let ledger = latest.display.progress, ledger.taskID == run.id, let progress = latest.progressRequest {
            latest.display.answer = run.error == "projectEditApproval" && ledger.phase == .waiting
                ? editProgress(progress.question, batch: edit)
                : ledger.answer(to: progress.question, approval: pendingApproval)
            if progress.change != nil,
               let user = app.chats.first(where: { $0.id == request.scope.chatID })?.messages.first(where: { $0.id == request.origin }),
               latest.repeatsRequirement(user, in: request) {
                latest.repeatsOriginal = true
            }
            if progress.change == nil || latest.repeatsOriginal == true {
                // Do not acknowledge any preceding pending amendments.
                latest.display.status = .applied
                context.requests[run.id]?.followUps?[latest.display.sequence - 1] = latest
                return
            }
            // Admission must check the same remaining clause as dispatch.
            request.followUps?[latest.display.sequence - 1] = latest
        }
        let steering = request.steering
        guard steering.sequence > 0 else { throw ObsoleteAttempt() }
        if steering.excludesHistory, request.selection?.reference != nil ||
            request.selection?.workspaceSources?.contains(where: { $0.kind == .message || $0.kind == .memory }) == true {
            throw Abort(.conflict, reason: "Remove the prior source or clarify which material to use.")
        }
        let unsentQuestion = request.pendingQuestion.map { $0.sideDispatchID == nil } ?? false
        guard hasReplySlot(run.id, reserving: unsentQuestion ? 1 : 0) else {
            throw Abort(.conflict, reason: "The last reply is in progress. Queue this message or send it after the task finishes.")
        }
        if let answer = latest.display.answer {
            context.requests[run.id]?.followUps?[latest.display.sequence - 1].display.answer = answer
        } else if latest.questionText != nil {
            latest.questionDelivery = .separate
            guard !request.hasQuestion, latest.display.status == .received,
                  let delivery = availableQuestionDelivery(latest) else {
                throw Abort(.conflict, reason: "Queue the separate question or send it when this task finishes.")
            }
            latest.questionDelivery = delivery
            if delivery == .combined,
               let user = app.chats.first(where: { $0.id == request.scope.chatID })?.messages.first(where: { $0.id == request.origin }),
               latest.repeatsRequirement(user, in: request) {
                latest.questionDelivery = .separate
                latest.repeatsOriginal = true
            }
            context.requests[run.id]?.followUps?[latest.display.sequence - 1] = latest
            if latest.steeringText == nil { return }
        }
        // A pending edit binds exact targets and bytes. Even an amendment
        // permitting writes cannot transfer that review to a changed plan.
        guard run.status == .waiting, request.needsNewApproval != true, pendingApproval,
              steering.readOnly || run.error == "projectEditApproval" else { return }
        // Only an undecided proposal can be superseded. A decision may
        // already have written to disk before the host lost its response.
        if run.error == "projectEditApproval" {
            guard let edit, edit.selected == nil else { return }
        }
        requeueForSteering(at: index)
    }

    mutating func requeueForSteering(at index: Int) {
        context.requests[runs[index].id]?.editWaitID = nil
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
        var lastPending: Int?
        for i in items.indices where items[i].display.mode == .steer && items[i].independentQuestion != true && items[i].display.status == .received {
            let item = items[i].display
            items[i].display.continued = item.sequence == snapshot.sequence ? true : nil
            lastPending = item.sequence
        }
        guard let lastPending else { return }
        context.requests[id]?.followUps = items
        try markSteering(id, through: lastPending, as: .applied)
        revise()
    }
}

private extension TaskProgress {
    static func onlyProgress(_ text: String) -> Bool {
        // Require the complete clause, including any prefix, before quote removal.
        guard text.utf8.count <= 160 else { return false }
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "?？")))
        let zh = #"(?:请问[，, ]*)?(?:现在|目前|当前)?(?:任务的?)?(?:进度(?:如何|怎样|怎么样|到哪了?)?|到哪(?:一?步)?了?|哪一步了?|完成了?吗|任务怎么样了|还(?:剩|要)(?:几|多少)步)(?:了|呢)?"#
        let task = #"(?:this|the current) task"#
        let status = #"(?:what(?:['’]s| is) )?(?:(?:the |your |our )?(?:progress|status)(?: of \#(task))?|\#(task)['’]s (?:progress|status))"#
        let en = #"how far (?:along )?are (?:we|you)|where are (?:we|you)|what(?:['’]s| is) left|are you done|is \#(task) (?:complete|done)"#
        return prompt.range(of: "^(\(zh)|\(status)|\(en))$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    func answer(to text: String, approval: Bool) -> String {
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
