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
        guard input.inputPolicyVersion == AppState.currentInputPolicy else { throw FollowUpError.changed }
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
        guard let basis, basis.selectionPolicy == AppState.currentInputPolicy,
              selection?.areaChange == nil, selection?.chatBrowse == nil, selection?.agentTools == nil,
              homeResearch == nil, selection?.delivery == nil, !usesPreferredName, sensitiveReply == nil, handoffDigest == nil,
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
                  deviceTurn?.target == nil, deviceTurn?.action == nil else { return [] }
            // An ordinary lookup consumes no consent for future amendments.
            // Each addition needs its own approval for the frozen recipient.
            if !basis.defaultTools && !continuingTeam && ((lookupCount ?? 0) > 0 || basis.operationGrants != nil) { return [] }
        }
        if let hostActionAttempt {
            // Only a live worker can adopt a correction after host I/O.
            // An interrupted handoff has no worker to resume or replay it.
            guard basis.defaultTools, hostActionAttempt == attemptID,
                  let offset = state.homeRunOffset(taskID), state.runs[offset].status == .running,
                  let receipt = state.runs[offset].hostReview, receipt.attempt == hostActionAttempt,
                  receipt.status != .unknown else { return [.queue] }
        }
        if (deviceTurn?.target != nil && projectWork == nil && editIntent == nil) ||
            editIntent.map({ state.editFolders?[$0.project]?.remoteSelection != nil }) == true {
            return [.queue]
        }
        return nil
    }

    /// Match the whole selection so a document, connector or new field
    /// cannot be silently carried into the separately reviewed amendment.
    func permitsCloudFollowUp(contextRevision: Int?) -> Bool {
        guard let selection else { return true }
        guard let basis, let contextRevision,
              (selection.approvePreference == true) == (basis.cloudPreferenceRevision != nil) else { return false }
        var allowed = TurnSelection(revision: contextRevision)
        // The original task keeps its frozen limit and its existing charges.
        // A follow-up has no field that can renew or extend that allowance.
        allowed.executionTokenLimit = selection.executionTokenLimit
        allowed.modelID = modelID
        allowed.connectionID = connectionID
        allowed.credentialRevision = credentialRevision
        allowed.preferenceRevision = preferenceRevision
        allowed.approvePreference = selection.approvePreference
        if continuingTeam {
            // Only the already reviewed original can be delegated. As soon
            // as an amendment is saved, permitsSubagents closes all child
            // dispatches. The approved parent alone receives the new text.
            allowed.lookup = true
            allowed.subagents = true
            allowed.sharedSubagentInput = selection.sharedSubagentInput
        }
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
              input.inputPolicyVersion == AppState.currentInputPolicy, pin.basis?.selectionPolicy == AppState.currentInputPolicy,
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
            do { try CloudBoundary.validate(text) }
            catch { throw FollowUpError.unsupported }
        }
        if input.mode == .steer {
            guard input.expectedApproval == nil, runs[index].editInquiry == nil, handoff(forTargetTask: task) == nil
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
        // Bound each message on admission. Queue entries are separate turns,
        // and the model's actual context budget applies to the steering text.
        let additions = pin.followUps ?? []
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
            let board = devices
            app.chats[chat].messages.append(message)
            try enqueueMessage(message, input:selection, replyID:reply, deviceID:device, scope:scope, model:model,
                               hostInfo:host.deviceDescription, submissionDigest:digest)
            // Do not replace the active turn's device display or target.
            devices = board
            context.requests[reply]?.queuedAfter = task
            queued = reply
        }
        var receipt = ChatFollowUp(id:id, chatID:input.chatID, taskID:task, originMessageID:pin.origin,
            attemptID:input.attemptID, mode:input.mode, text:text, sequence:additions.count + 1,
            status:queued == nil ? .received : .queued, queuedTaskID:queued)
        if input.mode == .steer {
            // New amendments always belong to the main task. reviewSteering
            // rejects incompatible legacy questions before this can commit.
            receipt.progress = progress
            receipt.replacesDraft = true
        }
        var incoming = RunFollowUp(deviceID: device, requestID: input.requestID, digest: digest, display: receipt,
                                   cloudModel: input.approveCloud ? basis.target : nil,
                                   cloudPreferenceRevision: input.cloudPreferenceRevision)
        if input.mode == .steer && (input.homeTask != nil || !text.utf8.elementsEqual(input.text.utf8)) {
            incoming.normalizedDigest = try incoming.submissionDigest(in: pin)
        }
        // Inspect the proposal against its original stamp, before adding any amendment.
        let edit = input.mode == .steer && runs[index].error == "projectEditApproval"
            ? waitingProjectEdit(for: incoming, directory: host.directory) : nil
        context.requests[task]?.followUps = additions + [incoming]
        context.followUpOwners[FollowUpKey(device: device, request: input.requestID)] = task
        context.followUpRevision = app.revision + 1
        if input.mode == .steer { try reviewSteering(at: index, edit: edit) }
    }
}
