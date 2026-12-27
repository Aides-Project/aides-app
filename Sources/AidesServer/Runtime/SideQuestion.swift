import AidesCore
import AidesExecution
import Foundation

/// An explicitly separate question does not revise the plan. It is answered
/// on the same local task using a reply slot, with no history or tools.
struct SideQuestionPending: Error {}

enum QuestionDelivery { case separate, combined }

extension RunFollowUp {
    /// Absence means ordinary steering. An explicit false records that the
    /// full question and amendment belong to a single replacement reply.
    var questionDelivery: QuestionDelivery? {
        get { independentQuestion.map { $0 ? .separate : .combined } }
        set { independentQuestion = newValue.map { $0 == .separate } }
    }

    /// Bind the delivered answer to the exact user text, request, run,
    /// sequence and call receipt. Live progress is a separate projection.
    func verifiedSideDigest() throws -> String {
        var sealed = self
        sealed.sideReplyDigest = nil
        sealed.display.progress = nil
        return try TaskBasis.fingerprint(sealed)
    }

    var questionText: String? { separateRequest?.question }

    /// Keep the receipt verbatim. Only a substantive instruction after an
    /// explicit return to the task participates in subsequent planning.
    var steeringText: String? {
        if let progress = answeredProgress { return repeatsOriginal == true ? nil : progress.change }
        guard independentQuestion == true, let request = separateRequest else { return display.text }
        return repeatsOriginal == true ? nil : request.change
    }

    /// Only a direct restatement of an existing final requirement can
    /// leave an in-flight reply intact. Recheck on dispatch and replay.
    func repeatsRequirement(_ user: Message, in pin: ContextRequest) -> Bool {
        guard user.id == pin.origin, user.role == .user, pin.selection == nil,
              pin.basis?.attachmentDigest == nil, (pin.lookupCount ?? 0) == 0,
              pin.followUps?.allSatisfy({
                  $0.display.mode == .queue || $0.display.id == display.id || $0.hostProgressOnly
              }) == true,
              let basis = pin.basis, (try? TaskBasis.fingerprint(user)) == basis.originDigest,
              let change = separateRequest?.change else { return false }
        return Self.alreadyRequired(change, in: user.text) || Self.fieldReminder(change, in: user.text)
    }

    private static let statementEnds = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.!！"))

    private static func lastInstruction(_ original: String) -> (before: Substring, line: String)? {
        guard original.utf8.count <= 4096, RecallPolicy.direct(original) == original,
              !original.contains(where: { ":：;；\n".contains($0) }) else { return nil }
        let text = original.trimmingCharacters(in: statementEnds)
        guard let last = text.split(whereSeparator: { "。.!！".contains($0) }).last else { return nil }
        return (text[..<last.startIndex], last.trimmingCharacters(in: .whitespaces))
    }

    static func alreadyRequired(_ change: String, in original: String) -> Bool {
        guard let original = lastInstruction(original) else { return false }
        let reminder = change.trimmingCharacters(in: statementEnds)
        return !reminder.isEmpty && original.line == reminder && !original.before.localizedCaseInsensitiveContains(reminder)
    }

    /// Require a single positioned value and an explicit second mention
    /// making its field mandatory. Match a complete name from the original,
    /// never just a shared suffix or the value of an unrelated field.
    private static func fieldReminder(_ change: String, in original: String) -> Bool {
        // Han script extensions also match 。. Keep punctuation outside the name.
        guard let note = change.wholeMatch(of: /(?:记得|保留|不要省略)(首行|第一行|末行|最后一行|最后)的([\p{Han}&&\p{L}]{2,12})[。！]?/),
              let last = lastInstruction(original),
              let rule = last.line.wholeMatch(of: /(首行|第一行|末行|最后一行)(?:写上|保留)(?:本次)?([\p{Han}&&\p{L}]{2,12})\s+[\w-]{1,64}[，,]必须包含([\p{Han}&&\p{L}]{2,12})/),
              rule.output.2.hasSuffix(String(rule.output.3)), !last.before.contains(String(rule.output.3)),
              note.output.2 == rule.output.2 || note.output.2 == rule.output.3 else { return false }
        func first(_ position: Substring) -> Bool { position == "首行" || position == "第一行" }
        return first(note.output.1) == first(rule.output.1)
    }

    private var separateRequest: (question: String, change: String?)? {
        splitQuestion(forProgress: false)
    }

    func splitQuestion(forProgress: Bool) -> (question: String, change: String?)? {
        let text = display.text
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        guard display.mode == .steer, forProgress || cloudModel == nil, text.utf8.count <= 1024,
              let end = text.firstIndex(where: { "？?".contains($0) }) else { return nil }
        let marker = text.range(
            of: #"^\s*(?:(?:插问|顺便问)(?:一下|一句|一个小?问题)?|(?:a )?(?:side|quick|separate) question\b)\s*[:：,，-]?\s*"#,
            options: options)
        let start = marker?.upperBound ?? text.startIndex
        guard start < end else { return nil }
        let question = String(text[start...end])
        let tail = text[text.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.contains("\n"), RecallPolicy.direct(text).contains(where: { "？?".contains($0) }),
              forProgress || !SteeringSnapshot.restrictions(RecallPolicy.direct(text)).readOnly else { return nil }
        // No marker requires the user to explicitly resume the original task.
        if tail.isEmpty { return marker == nil ? nil : (question, nil) }
        let handoff = #"^(?:(?:请)?(?:先(?:回答|答复|答|告诉)(?:我|这[个一][问点题])?[，, ]*)?(?:再|然后)?(?:继续|接着)|(?:please )?(?:(?:answer(?: this)?|tell me) first[, ]+)?(?:(?:and )?then )?(?:continue|resume)\b)"#
        guard let resume = tail.range(of: handoff, options: options) else { return forProgress ? (question, tail) : nil }
        let rest = tail[resume.upperBound...]
        let boundary = rest.firstIndex { "，,。.!！;；\n".contains($0) } ?? rest.endIndex
        let object = rest[..<boundary].trimmingCharacters(in: .whitespaces)
        // Only bare resumption or a direct reference to the task is
        // disposable. Even one word may change language, style or scope.
        let task = #"^(?:(?:做|写|完成)?(?:你?(?:之前|刚才|原来?)的?)?(?:任务|计划|清单|提纲)|(?:with )?(?:the|your) (?:original )?(?:task|plan|checklist|outline))$"#
        guard object.isEmpty || object.range(of: task, options: options) != nil else { return (question, tail) }
        let change = rest[boundary...].drop { $0.isWhitespace || "，,。.!！;；".contains($0) }
        return (question, change.isEmpty ? nil : String(change))
    }
}

extension ServerState {
    /// Normally one slot is needed for each answer. The serial worker may
    /// instead keep an unchanged main result already in flight, but only
    /// within its live attempt. A restart loses that in-memory result.
    func availableQuestionDelivery(_ item: RunFollowUp) -> QuestionDelivery? {
        let id = item.display.taskID
        guard item.questionDelivery == .separate, item.questionText != nil else { return nil }
        if hasReplySlot(id, reserving: 1) { return .separate }
        guard hasReplySlot(id), let pin = context.requests[id],
              let attempt = pin.attemptID, attempt == item.display.attemptID,
              runs.contains(where: { $0.id == id && $0.status == .running }),
              pin.followUps?.contains(where: {
                  $0.display.id != item.display.id && $0.display.mode == .steer && $0.display.status == .received
              }) != true,
              let main = context.calls.values.first(where: {
                  $0.taskID == id && $0.attemptID == attempt && $0.modelID == pin.modelID &&
                      $0.purpose == .reply && $0.dispatchedAt != nil && $0.receivedAt == nil
              }) else { return nil }
        if item.steeringText == nil { return .separate }
        // The original result is now stale. Only a host-identified plain
        // local answer can use the last slot for both parts, never an
        // operation, another question, or a dedicated presentation format.
        guard main.allowsCombinedQuestion == true, !pin.hasQuestion,
              pin.projectWork == nil, pin.editIntent == nil, pin.editBlock == nil,
              pin.deviceTurn?.target == nil, pin.deviceTurn?.action == nil,
              pin.handoffDigest == nil, pin.sensitiveReply == nil, context.mail[id] == nil
        else { return nil }
        return .combined
    }
}

extension ContextRequest {
    var pendingQuestion: RunFollowUp? {
        followUps?.first { $0.independentQuestion == true && $0.display.status == .received && $0.sideReplyID == nil }
    }
    var hasQuestion: Bool { followUps?.contains { $0.questionDelivery != nil } == true }
}

private enum SideAnswer {
    static let guidance = """
    Answer this separate question briefly in the user's language. Give only the answer. \
    The original task continues separately. No tools, earlier context or documents are available here. \
    If the answer depends on them, say what is missing.
    """

    static func display(_ result: CallResult) -> String? {
        let text = result.output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let proposal = PresentationProposal.parse(text, offer: nil)
        guard !text.isEmpty, text.utf8.count <= 4096, CloudBoundary.classify(text) == .ordinary,
              text.range(of: #"</?(?:think|analysis|reasoning)>|<\||AIDES-PRESENTATION/|\[[RA]\d+\]"#,
                         options: [.regularExpression, .caseInsensitive]) == nil,
              proposal.isPlainAnswer, proposal.text == text else { return nil }
        return text
    }
}

extension DispatchPolicy {
    /// The signed origin still belongs to this claim. Only the exact accepted
    /// question may take its place in this isolated auxiliary reply.
    func validateSideQuestion(in state: ServerState) throws {
        let input = plan.input
        guard let id = plan.sideQuestionID, model.kind.isLocal, plan.purpose == .reply,
              let pin = state.context.requests[claim.run.id], let item = pin.pendingQuestion,
              item.display.id == id, item.display.taskID == claim.run.id, item.display.chatID == claim.chatID,
              item.display.originMessageID == claim.origin, item.cloudModel == nil,
              pin.sensitiveReply == nil, state.context.mail[claim.run.id] == nil,
              plan.trace.restricted, plan.presentationOffer == nil,
              input.applicationInstructions == SideAnswer.guidance,
              input.currentMessage.role == .user, input.currentMessage.sourceMessageID == id,
              input.currentMessage.text == item.questionText, input.localOnly,
              input.userUpdates.isEmpty, input.history.isEmpty, input.blocks.isEmpty,
              input.excerpts.isEmpty, input.attachments.isEmpty, input.preference == nil,
              ContextBudget(model: model, purpose: .reply).accommodates(input) else { throw ObsoleteAttempt() }
        if item.repeatsOriginal == true {
            guard let user = state.app.chats.first(where: { $0.id == claim.chatID })?.messages.first(where: { $0.id == claim.origin }),
                  item.repeatsRequirement(user, in: pin) else { throw ObsoleteAttempt() }
        }
        try state.requirePairedDevice(item.deviceID)
        try state.validateRequest(claim.run, model: model)
    }
}

extension ServerState {
    /// The next authorized main dispatch and the commit of an already
    /// in-flight main result are the two durable ways to leave a question.
    /// A restored claim alone is not evidence of either.
    mutating func confirmMainContinuation(_ id: UUID, since revision: Int) throws {
        guard let index = context.requests[id]?.followUps?.firstIndex(where: {
            $0.independentQuestion == true && $0.display.continued == false
        }), var item = context.requests[id]?.followUps?[index] else { return }
        // The continuation bit is part of the existing sealed receipt.
        // Never issue a replacement seal over an unverified answer.
        if let digest = item.sideReplyDigest {
            guard item.display.status == .applied, item.display.answer != nil,
                  try item.verifiedSideDigest() == digest else { throw ObsoleteAttempt() }
        } else {
            guard item.display.status == .unapplied, item.display.answer == nil else { throw ObsoleteAttempt() }
        }
        item.display.continued = true
        if item.sideReplyDigest != nil { item.sideReplyDigest = try item.verifiedSideDigest() }
        context.requests[id]?.followUps?[index] = item
        // Coalesce with an adoption or completion in this transaction.
        if app.revision == revision { revise() }
        context.followUpRevision = app.revision
    }
}

extension ModelGateway {
    /// Called by the serial worker only. If generation fails, explicitly
    /// leave the separate question unapplied and keep the main result.
    func answerQuestion(_ item: RunFollowUp, claim: ClaimedReply, model: ModelProfile,
                        registry: ComponentRegistry) async throws {
        guard let question = item.questionText else { throw ObsoleteAttempt() }
        let input = ModelContext(applicationInstructions: SideAnswer.guidance,
            currentMessage: .init(role: .user, text: question, localOnly: true, sourceMessageID: item.display.id))
            .including([], localOnly: true, removalOrder: [])
        var plan = ContextPlan(purpose: .reply, input: input, trace: .init())
        plan.trace.restricted = true
        plan.sideQuestionID = item.display.id
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        let result: CallResult?
        // After a restart, an uncertain handoff has already spent its slot.
        // Never replay it at the expense of the original task.
        let state = await store.snapshot()
        let canSend = item.sideDispatchID == nil && state.availableQuestionDelivery(item) == .separate
        do { result = canSend ? try await invoke(policy) : nil }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch is ApprovalExpired { throw ApprovalExpired(StorageError("The question's approval changed.")) }
        catch {
            try Task.checkCancellation()
            result = nil
        }
        let answer = result.flatMap(SideAnswer.display).flatMap { $0 == question ? nil : $0 }
        do {
            try await store.update { state in
                try policy.validate(state, verifyFiles: false)
                let id = claim.run.id
                guard let index = state.context.requests[id]?.followUps?.firstIndex(where: {
                    $0.display.id == item.display.id
                }) else { throw ObsoleteAttempt() }
                if let result {
                    guard state.context.requests[id]?.followUps?[index].sideDispatchID == result.id,
                          state.context.calls[result.id]?.purpose == .reply,
                          state.context.calls[result.id]?.modelID == model.id,
                          state.receive(result, for: claim.owner) else { throw ObsoleteAttempt() }
                    state.context.requests[id]?.followUps?[index].sideReplyID = result.id
                }
                guard var receipt = state.context.requests[id]?.followUps?[index] else { throw ObsoleteAttempt() }
                receipt.display.answer = answer
                receipt.display.status = answer == nil ? .unapplied : .applied
                receipt.display.continued = false
                if answer != nil { receipt.sideReplyDigest = try receipt.verifiedSideDigest() }
                state.context.requests[id]?.followUps?[index] = receipt
                state.context.followUpRevision = state.app.revision + 1
                state.revise()
            }
        } catch {
            if let result { try? await account(result, owner: claim.owner) }
            throw error
        }
    }
}
