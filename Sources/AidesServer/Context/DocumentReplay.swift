import AidesCore
import AidesExecution
import Foundation

/// A document fragment makes a reply restricted, even when the only source
/// was ordinary conversation. Reopen that case through its actual final frame,
/// never by clearing "restricted" or granting access to a tool or a source.
enum DocumentReplay {
    struct Proof: Codable, Sendable {
        let input: String
        var output: String?
    }

    /// Scratch values for one immutable ChatHistory walk. A second viewer,
    /// another dispatch or a changed snapshot must start from scratch.
    struct Scan {
        fileprivate var requests = Set<UUID>()
        fileprivate var pairs = [UUID: WorkingDocument.Pair]()
        fileprivate var summaries = [UUID: WorkingDocument.Change]()
    }

    private static func ordinary(_ pin: ContextRequest, in state: ServerState) -> Bool {
        WorkingDocument.authorized(pin) && pin.selection == nil && pin.queuedAfter == nil &&
        pin.needsNewApproval != true && pin.basis?.attachmentDigest == nil && pin.basis?.reference == nil &&
        pin.projectWork == nil && pin.editIntent == nil && pin.editBlock == nil && pin.hostActionAttempt == nil &&
        pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil && pin.deviceTurn?.clarify != true &&
        pin.steeredReplyID == nil && pin.steering.sequence == 0 && pin.followUps?.isEmpty != false &&
        pin.preferenceRevision == state.app.settings.preferenceRevision &&
        state.context.mail[pin.taskID] == nil && state.pendingChatAttachments?[pin.taskID] == nil
    }

    private static func stamp(_ id: UUID, pin: ContextRequest, frame: DocumentFrame,
                              in state: ServerState) throws -> String {
        var snapshot = frame
        snapshot.replay = nil
        var keys = ["chat-document/1", id.uuidString, pin.taskID.uuidString, pin.origin.uuidString,
                    pin.attemptID?.uuidString ?? "", pin.deviceID.uuidString, pin.modelID.uuidString,
                    pin.basis?.originDigest ?? "", try TaskBasis.fingerprint(snapshot),
                    pin.deviceTurn?.modelFacts(available: false) ?? "", String(pin.preferenceRevision), String(pin.cutoff)]
        for entry in snapshot.entries {
            if let key = entry.id {
                keys.append(String(state.contextVisibility?[key] ?? -1))
                if entry.role == .assistant {
                    keys.append(String(state.context.traces[key]?.completedAtRevision ?? -1))
                }
            }
        }
        return try TaskBasis.fingerprint(keys)
    }

    /// The transport has finished fitting. A lookup catalog, a dropped draft,
    /// a note, a tool result or an unidentified progress block cannot qualify.
    static func capture(id: UUID, pin: ContextRequest, plan: ContextPlan, input: ModelContext,
                        frame: DocumentFrame, in state: ServerState) -> Proof? {
        let deps = plan.dependencies
        guard plan.purpose == .reply, plan.sideQuestionID == nil, plan.inlineComparison == nil,
              (plan.ordinaryToolStep ?? 0) == 0, plan.trace.restricted, plan.trace.sources.isEmpty,
              plan.trace.localHistory == nil, plan.trace.localMemory == nil, plan.trace.localReplayRevision == nil,
              ordinary(pin, in: state), frame.isolated != true,
              let call = state.context.calls[id], call.purpose == .reply, call.subagent == nil,
              call.operationReview == nil, call.inlineReviewFor == nil,
              deps.lookup.isSubset(of: [.historyAvailable]), deps.mandatory.isEmpty,
              deps.explicitReference == nil, !deps.deviceOperation, !deps.mail, deps.serviceReceipt == nil,
              deps.projectTool == nil, deps.canvasRevision == nil, deps.orderedMessagePicks == nil,
              deps.toolDocumentSources.isEmpty, deps.toolOriginalLocations.isEmpty,
              input.attachments.isEmpty, input.excerpts.isEmpty, input.userUpdates.isEmpty else { return nil }
        var document = false
        for message in input.history {
            guard let key = message.sourceMessageID, case let .history(source, role, text) = deps.history[key],
                  source == key, role == (message.role == .user ? .user : .assistant),
                  message.text.utf8.elementsEqual(text.utf8) else { return nil }
            if deps.inherited.contains(key), role == .assistant {
                guard state.context.requests[key]?.documentReplyCall != nil else { return nil }
                document = true
            }
        }
        for block in input.blocks {
            guard block.kind == .progress, block.offers == nil,
                  deps.blocks[block.citation]?.isSubset(of: [.historyAvailable]) == true else { return nil }
            if block.citation == DeviceTurn.citation {
                guard let role = pin.deviceTurn, block.text == role.modelFacts(available: false) else { return nil }
            } else {
                guard deps.document?.fragments[block.citation] != nil else { return nil }
                document = true
            }
        }
        guard document, let digest = try? stamp(id, pin: pin, frame: frame, in: state) else { return nil }
        return Proof(input: digest)
    }

    /// Called in the same transaction that inserted the actual answer.
    static func finish(id: UUID, in state: inout ServerState) {
        guard let call = state.context.calls[id], var frame = call.documentFrame, var proof = frame.replay,
              call.receivedAt != nil, let pin = state.context.requests[call.taskID],
              pin.attemptID == call.attemptID, pin.documentSequence == frame.ordinal,
              let end = state.context.traces[call.taskID]?.completedAtRevision,
              let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
              let answer = chat.messages.first(where: { $0.id == call.taskID && $0.role == .assistant }) else { return }
        proof.output = DocumentFrame.digest("\(proof.input)/\(end)/" + answer.text)
        frame.replay = proof
        state.context.calls[id]?.documentFrame = frame
        state.context.requests[call.taskID]?.documentReplyCall = id
    }

    /// Only positions already admitted by this very scan can be parents.
    /// This is deliberately independent of local standing instructions and
    /// LocalPair, which have different grants and their own replay rules.
    static func permits(_ task: Run, user: Message, answer: Message, request: ContextRequest, chat: Chat,
                        device: UUID, local: Bool, positions: [UUID: Int], byUser: [UUID: Run],
                        verified: Set<UUID>, state: ServerState, recipient: Run, scan: inout Scan) -> Bool {
        func validated(_ run: Run) -> Bool {
            if scan.requests.contains(run.id) { return true }
            guard let model = state.replyProfile(for: run),
                  (try? state.validateRequest(run, model: model)) != nil else { return false }
            scan.requests.insert(run.id)
            return true
        }

        guard let pin = state.context.requests[task.id], let id = pin.documentReplyCall,
              ordinary(request, in: state), request.basis?.target.provider.isLocal == local,
              request.taskID == recipient.id, validated(recipient),
              request.scope.workspaceID == state.workspaceID, request.scope.chatID == chat.id,
              request.basis?.approvedCloud == !local, (try? state.requirePairedDevice(device)) != nil,
              let trace = state.context.traces[task.id], trace.restricted, trace.localHistory == nil,
              trace.localMemory == nil, trace.localReplayRevision == nil,
              let end = trace.completedAtRevision, end <= request.historyEnd,
              let call = state.context.calls[id], call.taskID == task.id, call.modelID == request.modelID,
              call.purpose == .reply, call.subagent == nil, call.attemptID == pin.attemptID,
              call.dispatchedAt != nil, call.receivedAt != nil, call.operationReview == nil,
              let frame = call.documentFrame, frame.ordinal > 0, frame.ordinal == pin.documentSequence,
              let proof = frame.replay, proof.input == (try? stamp(id, pin: pin, frame: frame, in: state)),
              proof.output == DocumentFrame.digest("\(proof.input)/\(end)/" + answer.text) else { return false }

        func pair(_ run: Run, _ question: Message, _ reply: Message) -> WorkingDocument.Pair? {
            if let prior = scan.pairs[run.id], prior.user.id == question.id, prior.reply.id == reply.id {
                return prior
            }
            guard run.id == reply.id, run.chatID == chat.id, run.status == .completed, run.matches(question),
                  run.hostReview == nil, run.hostActionHistory?.isEmpty != false,
                  let origin = state.context.requests[run.id], ordinary(origin, in: state),
                  origin.origin == question.id, origin.scope.workspaceID == request.scope.workspaceID,
                  origin.scope.path == request.scope.path, origin.modelID == request.modelID,
                  origin.basis?.target.sameHistoryRecipient(as: request.basis?.target) == true,
                  origin.basis?.method == request.basis?.method, origin.connectionID == request.connectionID,
                  origin.credentialRevision == request.credentialRevision,
                  run.approvedCloud == !local, validated(run),
                  let receipt = state.context.traces[run.id], receipt.approved == !local, receipt.sources.isEmpty,
                  let revision = receipt.completedAtRevision, revision > origin.cutoff,
                  [question, reply].allSatisfy({ item in
                      item.privateReplyExpiry == nil && item.notificationKind == nil && item.handoff == nil &&
                      item.attachments?.isEmpty != false && state.context.forgotten[item.id] == nil &&
                      HistoryClassification.level(item.text) == .ordinary &&
                      state.projectedMessage(item, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(item.text.utf8)
                  }) else { return nil }
            let floor = state.contextVisibility?[question.id] ?? -1
            let seal = WorkingDocument.sourceStamp(run: run, floor: floor, reply: reply)
            let source = WorkingDocument.Source(user: question.id, reply: reply.id, revision: revision, stamp: seal)
            let checked = WorkingDocument.Pair(source: source, user: question, reply: reply)
            scan.pairs[run.id] = checked
            return checked
        }

        func parent(_ origin: UUID) -> WorkingDocument.Pair? {
            guard let i = positions[origin], let run = byUser[origin], positions[run.id] == i + 1,
                  let source = pair(run, chat.messages[i], chat.messages[i + 1]),
                  source.source.revision <= pin.historyEnd,
                  state.context.traces[run.id]?.restricted == false || verified.contains(run.id)
            else { return nil }
            return source
        }

        func summary(_ id: UUID, source: WorkingDocument.Pair) -> String? {
            guard let sent = state.context.calls[id],
                  let owner = state.context.requests[sent.taskID], owner.attemptID == sent.attemptID,
                  let read = sent.documentFrame, read.ordinal > 0 else { return nil }
            if owner.taskID == task.id {
                guard read.ordinal < frame.ordinal else { return nil }
            } else {
                guard let written = state.context.traces[owner.taskID]?.completedAtRevision,
                      written <= pin.historyEnd else { return nil }
            }
            if let prior = scan.summaries[id], prior.source == source.source { return prior.summary }
            guard let edit = owner.documentChanges?.first(where: { $0.call == id }),
                  edit.creator == owner.taskID, let writer = byUser[edit.origin], validated(writer),
                  WorkingDocument.accepts(edit, for: source, run: writer, chat: chat, pin: request,
                                          device: device, state: state) else { return nil }
            scan.summaries[id] = edit
            return edit.summary
        }

        guard pair(task, user, answer) != nil, let current = frame.entries.last, current.kind == .input,
              current.id == user.id, current.role == .user, current.update == nil,
              current.digest == DocumentFrame.digest(user.text) else { return false }
        var document = false
        var entries = frame.entries.dropLast().makeIterator()
        while let entry = entries.next() {
            guard entry.noteVersion == nil, entry.toolOriginal == nil, entry.foldedTool == nil else { return false }
            switch entry.kind {
            case .instruction:
                let preference = String(state.app.settings.preference.prefix(2_000))
                guard entry.preferenceRevision == pin.preferenceRevision,
                      pin.basis?.sourceLimits?.instructions != false,
                      request.basis?.sourceLimits?.instructions != false,
                      local || (pin.basis?.cloudPreferenceRevision == pin.preferenceRevision &&
                                request.basis?.cloudPreferenceRevision == pin.preferenceRevision),
                      HistoryClassification.level(preference) == .ordinary,
                      entry.digest == DocumentFrame.digest(preference)
                else { return false }
            case .progress:
                guard pin.deviceTurn != nil else { return false }
            case .history:
                if let part = entry.fragment {
                    guard let source = parent(part.source.user), part.source == source.source else { return false }
                    if let editID = part.change {
                        guard let summary = summary(editID, source: source), part.start == 0, part.bytes == summary.utf8.count,
                              entry.digest == DocumentFrame.digest(summary) else { return false }
                    } else {
                        guard let excerpt = WorkingDocument.excerpt(part, in: source),
                              entry.digest == DocumentFrame.digest(excerpt) else { return false }
                    }
                    document = true
                } else {
                    guard entry.role == .user, let key = entry.id, let source = parent(key),
                          entry.digest == DocumentFrame.digest(source.user.text),
                          let response = entries.next(), response.kind == .history, response.role == .assistant,
                          response.id == source.reply.id, response.digest == DocumentFrame.digest(source.reply.text)
                    else { return false }
                    if verified.contains(source.reply.id) { document = true }
                }
            default: return false
            }
        }
        return document
    }
}
