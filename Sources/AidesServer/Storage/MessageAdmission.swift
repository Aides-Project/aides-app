import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// A retry can only observe its accepted turn. Never recover by selecting
    /// the latest task, re-running an intent or reauthorizing old attachments.
    func acceptedSubmission(_ id: UUID?, digest: String?, chatID: UUID, deviceID: UUID,
                            legacyOrdinaryReceipt: Bool = false) throws -> Bool {
        try requirePairedDevice(deviceID)
        guard let id else { return false }
        if context.followUpOwners[FollowUpKey(device: deviceID, request: id)] != nil {
            throw Abort(.conflict, reason: "This message request has already been used. Review the original message.")
        }
        guard let run = runs.first(where: {
            $0.submissionID == id && $0.chatID == chatID && context.requests[$0.id]?.deviceID == deviceID
        }) else { return false }
        guard let digest, run.submissionDigest == digest, context.requests[run.id]?.scope.workspaceID == workspaceID,
              let chat = app.chats.first(where: { $0.id == chatID }), chat.messages.contains(where: run.matches) else {
            throw Abort(.conflict, reason: "This message request has already been used. Review the original message.")
        }
        if legacyOrdinaryReceipt {
            guard let pin = context.requests[run.id], let basis = pin.basis,
                  basis.selectionPolicy == nil, pin.taskID == run.id,
                  pin.origin == run.inputMessageID, pin.scope.chatID == chatID,
                  pin.homeResearch == nil, pin.handoffDigest == nil,
                  pin.projectWork == nil, pin.queuedAfter == nil else { return false }
        }
        return true
    }

    /// Both the user and an authenticated host delivery enter the ordinary
    /// reply queue. The host supplies a new, independent input for a handoff.
    mutating func enqueueMessage(_ message: Message, input: NewMessage, replyID: UUID, deviceID: UUID,
                                 scope: ResolvedScope, model: ModelProfile, hostInfo: DeviceDescription,
                                 projectWork: ProjectAuthority? = nil, submissionDigest: String? = nil,
                                 handoff: AreaHandoffRecord? = nil,
                                 homeResearch: HomeResearchGrant? = nil, agentToolRoute: Bool = false,
                                 browseRoute: Bool = false, areaChangeRoute: Bool = false) throws {
        guard input.inputPolicyVersion == AppState.currentInputPolicy ||
                (input.inputPolicyVersion == nil && input.selection?.messageOnly == true &&
                 input.selection?.compatibleWithMessageOnly == true) else { throw Abort(.conflict) }
        guard areaChangeRoute == (input.selection?.areaChange != nil),
              areaChangeRoute || input.selection?.handoffChatID == nil else { throw Abort(.badRequest) }
        if areaChangeRoute {
            guard let selection = input.selection, !agentToolRoute, !browseRoute,
                  input.expectedRoute == ChatModelRoute(model, in: app), input.modelID == model.id,
                  input.requestID != nil, input.expectedApproval == nil, input.cloudPreferenceRevision == nil,
                  homeResearch == nil, projectWork == nil, handoff == nil, input.sensitiveReply == nil,
                  input.targetDevice == nil, input.operation == nil, input.attachments?.isEmpty != false
            else { throw Abort(.badRequest) }
            try validateAreaChange(selection, scope: scope, model: model)
        }
        guard browseRoute == (input.selection?.chatBrowse != nil),
              agentToolRoute == (input.selection?.agentTools != nil) else { throw Abort(.forbidden) }
        if browseRoute {
            guard let selection = input.selection, selection.permitsChatBrowse, let grant = selection.chatBrowse,
                  grant.offer == agentToolOffer(for: deviceID), grant.offer.workspace == scope.workspaceID,
                  input.expectedRoute == ChatModelRoute(model, in: app), input.requestID != nil,
                  app.chats.contains(where: { $0.id == scope.chatID && $0.role == .task }),
                  !context.requests.values.contains(where: { $0.selection?.chatBrowse?.id == grant.id }),
                  !runs.contains(where: { $0.chatID == scope.chatID && !$0.status.isTerminal }),
                  homeResearch == nil, projectWork == nil, handoff == nil, input.sensitiveReply == nil,
                  input.targetDevice == nil, input.operation == nil, input.attachments?.isEmpty != false
            else { throw Abort(.conflict, reason: ChatBrowseAccess.notice) }
        }
        if agentToolRoute {
            guard app.chats.contains(where: { $0.id == scope.chatID && $0.role == .task }),
                  let selection = input.selection, selection.permitsAgentTools,
                  selection.agentTools?.offer == agentToolOffer(for: deviceID),
                  input.expectedRoute == ChatModelRoute(model, in: app), input.requestID != nil,
                  homeResearch == nil, projectWork == nil, handoff == nil, input.sensitiveReply == nil,
                  input.targetDevice == nil, input.operation == nil, input.attachments?.isEmpty != false,
                  !runs.contains(where: { $0.chatID == scope.chatID && !$0.status.isTerminal })
            else { throw Abort(.conflict, reason: AgentToolAccess.denied) }
        }
        let id = scope.chatID
        let attachments = input.attachments ?? []
        try requirePairedDevice(deviceID)
        guard let index = app.chats.firstIndex(where: { $0.id == id && $0.archivedAt == nil }),
              !runs.contains(where: { $0.id == replyID || $0.inputMessageID == message.id }),
              model.kind.isLocal || input.approveCloud == true ||
                  (handoff == nil && input.sensitiveReply != nil && input.approveCloud == false)
        else { throw Abort(.conflict) }
        var reply = Run(chatID: id, input: message, modelID: model.id,
                        authority: .frozen(cutoff: app.revision), approvedCloud: !model.kind.isLocal,
                        id: replyID, operationSeal: try projectWork.map { try TaskBasis.fingerprint($0) })
        reply.cloudCredentialRevision = app.cloudConnection(for: model)?.credentialRevision
        reply.cloudPreferenceRevision = model.kind.isLocal ? nil : input.cloudPreferenceRevision
        reply.submissionID = input.requestID
        reply.submissionDigest = submissionDigest
        reply.handoffID = handoff?.id
        reply.handoffDigest = try handoff?.digest()
        if let homeResearch, !HomeLegacyComparison.permits(homeResearch.subagents, delivery: homeResearch.delivery) {
            throw Abort(.conflict, reason: HomeLegacyComparison.notice)
        }
        if let selection = input.selection {
            if selection.sharedSubagentInput != nil {
                guard input.requestID != nil, selection.delivery == nil,
                      selection.sharedSubagentInput?.matches(message.text) == true,
                      selection.subagents == true, selection.lookup
                else { throw Abort(.conflict, reason: SharedSubagentGrant.notice) }
            }
            if let delivery = selection.delivery {
                guard SharedSubagentGrant.permitsComparison(delivery) else {
                    throw Abort(.conflict, reason: SharedSubagentGrant.pairNotice)
                }
                guard selection.scopedComparisonOnly, input.requestID != nil,
                      input.cloudPreferenceRevision == nil, input.expectedApproval == nil,
                      delivery.permitsInline(message.text, local: model.kind.isLocal)
                else { throw Abort(.badRequest, reason: SharedSubagentGrant.pairNotice) }
            }
            if selection.subagents == true {
                guard let route = input.expectedRoute, route == ChatModelRoute(model, in: app),
                      input.modelID == model.id, attachments.isEmpty, input.targetDevice == nil,
                      input.operation == nil, projectWork == nil, homeResearch == nil,
                      handoff == nil, input.sensitiveReply == nil
                else { throw Abort(.conflict, reason: "Review the model and sources for these read-only checks.") }
            }
            // A legacy choice can only belong to its already accepted task.
            // No ingress (including handoffs) can create or consume one.
            if let use = selection.preferredName {
                guard let choice = context.nameChoices[use.ticket], choice.reference == use,
                      choice.acceptedTask == replyID, use.device == deviceID,
                      use.workspace == workspaceID, use.chat == id else { throw Abort(.gone) }
            }
            try validateSelection(selection, chat: app.chats[index], model: model, device: deviceID)
        }
        var request = ContextRequest(
            scope: scope, deviceID: deviceID, taskID: reply.id, origin: message.id, modelID: model.id,
            connectionID: app.cloudConnection(for: model)?.id,
            credentialRevision: reply.cloudCredentialRevision, preferenceRevision: app.settings.preferenceRevision,
            cutoff: app.revision, selection: input.selection, reviewModelID: app.settings.reviewModelID,
            contextLength: model.contextLength
        )
        if !attachments.isEmpty {
            pendingChatAttachments = (pendingChatAttachments ?? [:])
            pendingChatAttachments?[reply.id] = PendingChatAttachments(deviceID: deviceID, files: attachments)
        }
        request.homeResearch = homeResearch
        request.projectWork = projectWork
        request.sensitiveReply = input.sensitiveReply
        request.handoffDigest = reply.handoffDigest
        let messageOnly = areaChangeRoute || browseRoute || agentToolRoute || homeResearch != nil || input.selection?.limitedToMessage == true || input.selection?.delivery != nil
        if !messageOnly {
            let turn = try Policy().resolveTurn(request, text:message.text, selected:input.targetDevice, cloud:!model.kind.isLocal,
                                               sender:input.senderDescription, hostInfo:hostInfo, in:self)
            if projectWork != nil && turn.clarify {
                throw Abort(.conflict,reason:"The project is bound to the workspace host. Review the target.")
            }
            request.deviceTurn = turn
        }
        if let zone = input.componentTimeZone, zone.utf8.count <= 80, TimeZone(identifier:zone) != nil {
            request.componentTimeZone = zone
        }
        if let locale = input.componentLocale, locale.utf8.count <= 80,
           locale.wholeMatch(of:/[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*/) != nil {
            request.componentLocale = locale
        }
        runs.append(reply)
        var board = devices ?? DeviceBoard()
        board.turns.removeAll { $0.chat == id }
        if let turn = request.deviceTurn { board.turns.append(turn) }
        devices = board
        if browseRoute {
            try request.freezeChatBrowse(reply, message: message, model: model, in: self)
        } else if agentToolRoute {
            try request.freezeAgentTools(reply, message: message, model: model, in: self)
        } else {
            try request.freeze(work: reply, model: model, in: self)
        }
        if input.selection?.canvasRevision != nil {
            guard ChatProjection.enabled, input.expectedRoute != nil, input.modelID == model.id,
                  input.targetDevice == nil, (try? canvasRevisionSource(request)) != nil else {
                throw Abort(.conflict, reason: "Review this canvas and model before sending.")
            }
        }
        _ = try RecordEvidence.shared.read(request,state:self,local:model.kind.isLocal,claim:true)
        context.requests[reply.id] = request
        if homeResearch != nil { context.homeResearchOffsets.append(runs.count - 1) }
        if browseRoute || agentToolRoute || request.usesPreferredName || homeResearch != nil {
            // Restrictions must already be visible to Home and search while
            // queued, on interruption, and even if there is never an answer.
            var fence = ContextTrace()
            fence.restricted = true
            context.traces[reply.id] = fence
        }
        context.replyRevision = app.revision + 1
    }
}
