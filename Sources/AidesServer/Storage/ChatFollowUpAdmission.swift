import AidesCore
import Foundation
import Vapor

struct FollowUpKey: Hashable, Sendable {
    let device: UUID
    let request: UUID
}

private enum FollowUpError {
    static var changed: Abort { Abort(.conflict, reason: "Review the active task and send again.") }
    static var reused: Abort {
        Abort(.conflict, reason: "This follow-up request changed. Review the message and send again.")
    }
    static var unsupported: Abort {
        Abort(.badRequest, reason: "Follow-ups are unavailable for this task or message.")
    }
}

extension AidesService {
    func followUp(in id: UUID, input: ChatFollowUpRequest, deviceID: UUID) async throws -> AppState {
        guard id == input.chatID else { throw FollowUpError.changed }
        let state = try await store.submitFollowUp(input, device: deviceID, host: host)
        if input.mode == .steer, let attempt = input.attemptID {
            let key = ChatSubmission.messageID(device: deviceID, chat: id, request: input.requestID)
            if let entry = state.chatFollowUps.first(where: { $0.id == key && $0.taskID == input.taskID }),
               entry.replacesDraft == true {
                let owner = AttemptToken(workspaceID: input.workspaceID, taskID: input.taskID, attemptID: attempt)
                await jobs.notifications.supersede(owner, through: entry.sequence)
            }
        }
        return state
    }

    func withdrawFollowUp(in id: UUID, input: ChatFollowUpWithdrawal, deviceID: UUID) async throws -> AppState {
        guard id == input.chatID else { throw FollowUpError.changed }
        return try await store.withdrawFollowUp(input, device: deviceID)
    }
}

private extension StateStore where State == ServerState {
    /// Matching a lost response, reading the progress snapshot and accepting
    /// this submission all happen on the existing store actor without an await.
    func submitFollowUp(_ input: ChatFollowUpRequest, device: UUID, host: Host) throws -> AppState {
        let state = snapshot()
        try state.requirePairedDevice(device)
        guard input.workspaceID == state.workspaceID else { throw FollowUpError.changed }
        let digest = try TaskBasis.fingerprint(input)
        let key = FollowUpKey(device: device, request: input.requestID)
        if let owner = state.context.followUpOwners[key] {
            guard owner == input.taskID, state.context.requests[owner]?.followUps?.contains(where: {
                $0.deviceID == device && $0.requestID == input.requestID && $0.digest == digest
            }) == true else { throw FollowUpError.reused }
            return state.chatState(for: device)
        }
        let progress = try inspect { _, tx in try TaskLedger(tx).summary(input.taskID)?.display }
        return try update { live in
            try live.requirePairedDevice(device)
            try live.receiveFollowUp(input, device:device, digest:digest, progress:progress, host:host)
            live.revise()
            return live.chatState(for: device)
        }
    }

    func withdrawFollowUp(_ input: ChatFollowUpWithdrawal, device: UUID) throws -> AppState {
        let state = snapshot()
        try state.requirePairedDevice(device)
        guard state.workspaceID == input.workspaceID,
              let addition = state.context.requests[input.taskID]?.followUps?.first(where: { $0.display.id == input.id }),
              addition.display.chatID == input.chatID, addition.display.taskID == input.taskID,
              addition.display.queuedTaskID == input.queuedTaskID, addition.display.mode == .queue else {
            throw FollowUpError.changed
        }
        if addition.display.status == .withdrawn { return state.chatState(for: device) }
        guard addition.display.status == .queued,
              state.context.requests[input.queuedTaskID]?.queuedAfter == input.taskID,
              state.runs.contains(where: { $0.id == input.queuedTaskID && $0.inputMessageID == input.id &&
                  $0.chatID == input.chatID && $0.status == .queued }) else {
            throw Abort(.conflict, reason: "This queued message has already started.")
        }
        return try update { live in
            try live.requirePairedDevice(device)
            _ = try live.cancelReply(input.queuedTaskID)
            return live.chatState(for: device)
        }
    }
}

extension ContextRequest {
    /// A hint for paired composers, derived from the same restrictions used
    /// on receipt. No selection, source or authority is sent to the client.
    /// Device, attempt, consent and operation checks still run on submission.
    func followUpModes(in state: ServerState) -> [ChatFollowUpMode]? {
        guard selection?.chatBrowse == nil, selection?.agentTools == nil, homeResearch == nil, selection?.delivery == nil, !usesPreferredName, let basis, sensitiveReply == nil, handoffDigest == nil,
              state.context.mail[taskID] == nil,
              selection?.handoffChatID == nil, selection?.canvasRevision == nil, selection?.canvasSummary == nil,
              selection?.analysisDocuments == nil, selection?.reportCanvas == nil, selection?.analysisConnector == nil
        else { return [] }
        // The predecessor is fixed for exactly one unamended question.
        // A separate queued message receives its own admission and scope.
        if selection?.messageOnly == true || basis.adjacentReplyDigest != nil {
            return basis.target.provider.isLocal ? [.queue] : []
        }
        if !basis.target.provider.isLocal {
            guard permitsCloudFollowUp(contextRevision: state.contextRevision),
                  basis.attachmentDigest == nil, projectWork == nil, editIntent == nil,
                  deviceTurn?.target == nil, deviceTurn?.action == nil,
                  (lookupCount ?? 0) == 0, basis.operationGrants == nil else { return [] }
        }
        if (deviceTurn?.target != nil && projectWork == nil && editIntent == nil) ||
            editIntent.map({ state.editFolders?[$0.project]?.remoteSelection != nil }) == true {
            return [.queue]
        }
        return nil
    }

    /// An empty review and a preference-only review carry no source grants.
    /// Match the entire frozen selection so new fields fail closed.
    func permitsCloudFollowUp(contextRevision: Int?) -> Bool {
        guard let selection else { return true }
        guard let basis, let contextRevision,
              (selection.approvePreference == true) == (basis.cloudPreferenceRevision != nil) else { return false }
        var allowed = TurnSelection(revision: contextRevision)
        allowed.modelID = modelID
        allowed.connectionID = connectionID
        allowed.credentialRevision = credentialRevision
        allowed.preferenceRevision = preferenceRevision
        allowed.approvePreference = selection.approvePreference
        return (try? TaskBasis.fingerprint(allowed)) == basis.selectionDigest
    }
}

private extension ServerState {
    mutating func receiveFollowUp(_ input: ChatFollowUpRequest, device: UUID, digest: String,
                                  progress: TaskProgress?, host: Host) throws {
        let task = input.taskID
        guard let index = runs.firstIndex(where: { $0.chatID == input.chatID && !$0.status.isTerminal }),
              runs[index].id == task, runs[index].inputMessageID == input.originMessageID,
              let pin = context.requests[task], pin.followUpTarget == input.attemptID,
              pin.queuedAfter == nil || pin.queueHistoryRevision != nil,
              let progress, progress.workspaceID == input.workspaceID, progress.chatID == input.chatID,
              progress.taskID == task, progress.originMessageID == input.originMessageID,
              progress.matchesFollowUpTarget(input.attemptID), progress.status == runs[index].status,
              progress.phase != .resumed || pin.pendingFollowUpAttemptID != nil,
              let chat = app.chats.firstIndex(where: { $0.id == input.chatID && $0.archivedAt == nil }),
              let model = replyProfile(for: runs[index]), model.id == input.expectedRoute.modelID,
              (app.chats[chat].modelID ?? app.settings.defaultModelID) == model.id,
              input.expectedRoute.available(in:app), pin.modelID == model.id,
              let basis = pin.basis, basis.target == TaskBasis.Model(model),
              pin.needsNewApproval != true, runs[index].error != "componentUnknown",
              (try? validateRequest(runs[index], model:model)) != nil else { throw FollowUpError.changed }
        // Revalidate the exact Home citation in the same transaction as
        // acceptance. A previous open or an unchanged task ID is insufficient.
        if let home = input.homeTask {
            guard home.viewer == device, home.task.taskID == task, home.task.chatID == input.chatID,
                  home.task.messageID == input.originMessageID, home.attemptID == input.attemptID,
                  let fresh = try? homeSnapshot(for: device, now: .now, conversationID: home.conversationID),
                  fresh.continuations?.contains(home) == true else { throw FollowUpError.changed }
        }
        let text = try AidesService.required(input.text,max:4000)
        guard CloudBoundary.classify(text) == .ordinary else { throw FollowUpError.unsupported }
        if pin.followUpModes(in: self)?.contains(input.mode) == false {
            if pin.selection?.messageOnly == true {
                throw Abort(.badRequest, reason: "This task uses only its original message. Send a separate message instead.")
            }
            throw FollowUpError.unsupported
        }
        if model.kind.isLocal {
            guard !input.approveCloud, input.cloudPreferenceRevision == nil else { throw FollowUpError.changed }
        } else {
            // The original approval is only evidence about the original turn.
            // Require a second, explicit decision for this text and recipient.
            guard input.approveCloud, basis.approvedCloud, runs[index].approvedCloud,
                  let preference = input.cloudPreferenceRevision, preference == app.settings.preferenceRevision,
                  pin.preferenceRevision == preference,
                  basis.cloudPreferenceRevision == nil || basis.cloudPreferenceRevision == preference,
                  pin.connectionID == input.expectedRoute.connectionID,
                  pin.credentialRevision == input.expectedRoute.credentialRevision,
                  basis.method == input.expectedRoute.method else {
                throw Abort(.forbidden, reason: "Review this message and the receiving model again.")
            }
            // Queue admission uses the new turn's actual prior range below.
            // An in-flight update cannot withdraw a previously sent range.
            if input.mode == .steer {
                if let issue = TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) {
                    throw Abort(.badRequest, reason: issue)
                }
            }
            do { try CloudBoundary.validate(text) }
            catch { throw FollowUpError.unsupported }
        }
        if input.mode == .steer {
            // A new ceiling needs a fresh review of the immediately
            // preceding messages. Steering cannot replace the frozen
            // interval or recall material already delivered.
            guard !RecallDirections(text).requiresRange else {
                throw Abort(.badRequest, reason: model.kind.isLocal
                    ? ContextRequest.localRangeNotice : TurnOmission.boundedRangeNotice)
            }
            // No note may acquire a broader audience by arriving in
            // pieces, even across devices or after earlier dispatches.
            if !model.kind.isLocal || basis.subagentVersion != nil {
                guard let original = app.chats[chat].messages.first(where: runs[index].matches),
                      !ModelInputAudience.isRestricted(original.text, updates: pin.steering.entries.map(\.text) + [text])
                else { throw Abort(.badRequest, reason: TurnOmission.audienceNotice) }
            }
            guard input.expectedApproval == nil, editInquiryLanguage(runs[index]) == nil, handoff(forTargetTask: task) == nil
            else { throw FollowUpError.unsupported }
            // A local method can use its existing on-host resources. A network
            // connector or a private copy needs a separate send review.
            for id in basis.selectedConnectors ?? [] {
                guard let binding = bindings?.first(where: { $0.id == id }),
                      let package = installed?[binding.component],
                      components.settings[id]?["connection"] == nil,
                      let operations = try? ComponentContextRead.available(binding, package: package,
                          state: self, basis: basis, offset: 0),
                      operations.allSatisfy({
                        !$0.privateTurn && $0.descriptor["effects"]?.strings.contains("outbound") == false
                      }) else { throw FollowUpError.unsupported }
            }
        }
        let additions = pin.followUps ?? []
        guard additions.count < 24, additions.reduce(text.utf8.count,{ $0 + $1.display.text.utf8.count }) <= 32768 else {
            throw Abort(.conflict, reason: "The follow-up limit was reached. Wait for this task to finish.")
        }
        let id = ChatSubmission.messageID(device:device, chat:input.chatID, request:input.requestID)
        guard !app.chats[chat].messages.contains(where: { $0.id == id }),
              !runs.contains(where: { $0.submissionID == input.requestID && context.requests[$0.id]?.deviceID == device })
        else { throw FollowUpError.reused }
        var queued: UUID?
        if input.mode == .queue {
            let reply = UUID()
            let message = Message(text, role:.user, id:id)
            // The follow-up version binds the review to the current settings.
            // It never grants a separate queued turn access to a preference.
            let selection = NewMessage(text:text, modelID:model.id, approveCloud:input.approveCloud,
                cloudPreferenceRevision:nil,
                computerObservation:nil, attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil,
                expectedRoute:input.expectedRoute, expectedApproval:input.expectedApproval, requestID:input.requestID)
            let scope = try resolve(app.chats[chat])
            // Without edit negotiation there is no review UI. Do not turn a
            // project edit into a plain reply or a generic device operation.
            if scope.projectID != nil, !ChatProjection.projectEditEnabled,
               ProjectEditDirective.parse(text) != nil {
                throw Abort(.upgradeRequired, reason: "Update Aides before queuing project edits.")
            }
            let board = devices
            app.chats[chat].messages.append(message)
            try enqueueMessage(message, input:selection, replyID:reply, deviceID:device, scope:scope, model:model,
                               hostInfo:host.deviceDescription, submissionDigest:digest,
                               editWorkspace:ChatProjection.projectEditEnabled ? host.directory : nil)
            // Do not replace the active turn's device display or target.
            devices = board
            context.requests[reply]?.queuedAfter = task
            queued = reply
        }
        var receipt = ChatFollowUp(id:id, chatID:input.chatID, taskID:task, originMessageID:pin.origin,
            attemptID:input.attemptID, mode:input.mode, text:text, sequence:additions.count + 1,
            status:queued == nil ? .received : .queued, queuedTaskID:queued)
        if input.mode == .steer { receipt.progress = progress }
        let incoming = RunFollowUp(deviceID: device, requestID: input.requestID, digest: digest, display: receipt,
                                   cloudModel: input.approveCloud ? basis.target : nil,
                                   cloudPreferenceRevision: input.cloudPreferenceRevision)
        // Inspect the proposal against its original stamp, before adding any amendment.
        let edit = input.mode == .steer && runs[index].error == "projectEditApproval"
            ? waitingProjectEdit(for: incoming, directory: host.directory) : nil
        context.requests[task]?.followUps = additions + [incoming]
        context.followUpOwners[FollowUpKey(device: device, request: input.requestID)] = task
        context.followUpRevision = app.revision + 1
        if input.mode == .steer {
            try reviewSteering(at: index, edit: edit)
            // Independent questions and status-only observations do not
            // participate in the main request, even on a second client.
            if context.requests[task]?.steering.sequence == receipt.sequence {
                context.requests[task]?.followUps?[additions.count].display.replacesDraft = true
            }
        }
    }
}
