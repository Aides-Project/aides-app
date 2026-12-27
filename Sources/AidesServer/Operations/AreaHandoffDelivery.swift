import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    struct HandoffNeedsReview: Error {}

    /// One commit owns destination selection, both messages, and the optional
    /// new task. The caller is already the worker holding the serial queue.
    func deliverHandoff(_ proposal: AreaHandoffProposal, claim: ClaimedReply,
                        store: StateStore<ServerState>) async throws -> UUID {
        try await store.update { state in
            try Task.checkCancellation()
            guard let workspace = state.workspaceID, workspace == claim.owner.workspaceID,
                  workspace == proposal.source.workspace, proposal.origin == claim.origin,
                  proposal.taskID == claim.run.id, proposal.attemptID == claim.owner.attemptID,
                  proposal.ordinal >= 0, claim.run.handoffID == nil,
                  let pin = state.context.requests[claim.run.id], pin.deviceID == proposal.device,
                  pin.attemptID == proposal.attemptID, pin.scope.chatID == claim.chatID,
                  pin.selection?.handoffChatID == proposal.targetChatID,
                  proposal.targetAreaID != pin.scope.areaID,
                  proposal.source.area == proposal.targetAreaID, proposal.source.project == proposal.projectID,
                  state.handoff(forTargetTask: claim.run.id) == nil else { throw ObsoleteAttempt() }
            try state.requirePairedDevice(pin.deviceID)
            if let previous = state.handoffs?.records.values.first(where: {
                $0.workspaceID == workspace && $0.sourceMessageID == claim.origin && $0.proposal.ordinal == proposal.ordinal
            }) {
                guard previous.sourceChatID == claim.chatID, previous.proposal == proposal else {
                    throw Abort(.conflict, reason: "This request was already delivered with different parameters.")
                }
                return previous.id
            }
            let sourceRun = try claim.index(in: state)
            guard let model = state.app.models.first(where: { $0.id == claim.run.modelID }),
                  let source = state.app.chats.firstIndex(where: { $0.id == claim.chatID }),
                  !state.app.chats[source].messages.contains(where: { $0.id == claim.run.id }),
                  state.runs[sourceRun].handoffID == nil else { throw ObsoleteAttempt() }
            try claim.validate(in: state, model: model)
            let revision = state.app.revision
            guard proposal.searchRevision == revision, pin.pendingQuestion == nil else { throw HandoffNeedsReview() }
            try proposal.validate(claim: claim, in: state, gateway: self)
            let input = try claim.run.acceptedInput(in: state.app.chats[source], request: pin)
            let chinese = pin.componentLocale?.lowercased().hasPrefix("zh") ??
                input.message.text.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) }
            let target = try state.handoffDestination(area: proposal.targetAreaID, project: proposal.projectID,
                                                      preferred: proposal.targetChatID, chinese: chinese)
            let detail = chinese ? "来自其他领域的修改请求" : "Change requested from another Area"
            let message = Message(ServerState.HandoffDisplay.text(detail, chinese: chinese), role: .user)
            let receipt = Message(chinese ? "已将请求送达归属领域，等待处理。" : "Request delivered to the owning Area. Awaiting action.",
                                  role: .assistant, id: claim.run.id)
            let now = Date()
            let record = AreaHandoffRecord(id: UUID(), workspaceID: workspace, sourceAreaID: pin.scope.areaID,
                                           sourceChatID: claim.chatID, targetChatID: state.app.chats[target].id,
                                           targetMessageID: message.id, targetTaskID: UUID(), proposal: proposal,
                                           createdAt: now, updatedAt: now, status: .delivered)
            if state.handoffs == nil { state.handoffs = .init() }
            state.handoffs?.records[record.id] = record
            state.app.chats[target].messages.append(message)
            state.app.chats[source].messages.insert(receipt, at: input.index + 1)
            state.transitionRun(at: sourceRun, to: .completed)
            state.runs[sourceRun].updatedAt = now
            state.discardChatAttachments(for: claim.run.id)
            // Exclude delivery receipts and requests from history and memory.
            var trace = ContextTrace()
            trace.restricted = true
            trace.completedAtRevision = state.app.revision + 1
            state.context.traces[claim.run.id] = trace
            try state.validateHandoffEndpoints(record)
            let status = try state.admitHandoff(record, target: target, confirmed: nil)
            state.handoffs?.records[record.id]?.status = status
            state.context.replyRevision = nil
            try Task.checkCancellation()
            state.revise()
            try state.confirmMainContinuation(claim.run.id, since: revision)
            return record.id
        }
    }

    /// A waiting delivery has no claim yet. Attach one only after explicit
    /// target-side selection. Never infer cloud approval from the source run.
    func startHandoff(_ id: UUID, deviceID: UUID, modelID: UUID, approveCloud: Bool,
                      expectedRoute: ChatModelRoute? = nil, store: StateStore<ServerState>) async throws -> UUID {
        try await store.update { state in
            _ = try policy.page(deviceID, in: state)
            guard let record = state.handoffs?.records[id], record.workspaceID == state.workspaceID else {
                throw Abort(.notFound)
            }
            try state.requirePairedDevice(record.deviceID)
            if let run = state.runs.first(where: { $0.id == record.targetTaskID }) {
                guard run.handoffID == id, run.modelID == modelID, run.approvedCloud == approveCloud,
                      run.handoffDigest == (try record.digest()) else { throw Abort(.conflict) }
                return run.id
            }
            guard record.status.needsInput,
                  let target = state.app.chats.firstIndex(where: { $0.id == record.targetChatID }),
                  (state.app.chats[target].modelID ?? state.app.settings.defaultModelID) == modelID,
                  let model = state.app.models.first(where: { $0.id == modelID }),
                  let route = ChatModelRoute(model, in: state.app),
                  approveCloud == !model.kind.isLocal, expectedRoute == route || (expectedRoute == nil && !approveCloud)
            else { throw Abort(.conflict, reason: "Review the destination model and its connection again.") }
            try state.validateHandoffEndpoints(record)
            let status = try state.admitHandoff(record, target: target, confirmed: route)
            guard status == .delivered else {
                throw Abort(.conflict, reason: "Review the target permissions and model for this request.")
            }
            state.handoffs?.records[id]?.status = .delivered
            state.handoffs?.records[id]?.updatedAt = .now
            state.context.replyRevision = nil
            state.revise()
            return record.targetTaskID
        }
    }
}

private extension ServerState {
    mutating func admitHandoff(_ record: AreaHandoffRecord, target: Int,
                               confirmed: ChatModelRoute?) throws -> AreaHandoffStatus {
        let chat = app.chats[target]
        guard let selected = chat.modelID ?? app.settings.defaultModelID,
              let model = app.models.first(where: { $0.id == selected && app.canUse($0, interactively: true) })
        else { return .needsModel }
        let source = record.proposal.source
        if !model.kind.isLocal {
            guard !source.localOnly else { return .needsModel }
            guard confirmed?.modelID == selected, confirmed?.available(in: app) == true else { return .needsAuthorization }
        }
        guard let message = chat.messages.first(where: { $0.id == record.targetMessageID }),
              let pin = context.requests[record.sourceTaskID] else { throw ObsoleteAttempt() }
        var selection: TurnSelection?
        if let id = source.binding {
            guard let binding = try? activeBinding(id), binding.kind == .connector, connectionEnabled(for: id),
                  binding.area == record.targetAreaID, binding.generation == source.generation,
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == chat.projectID }),
                  model.kind.isLocal || binding.eligible, !binding.manual || confirmed != nil else {
                return .needsAuthorization
            }
            var choice = TurnSelection(revision: contextRevision ?? 0)
            choice.modelID = model.id
            choice.connectionID = app.cloudConnection(for: model)?.id
            choice.credentialRevision = app.cloudConnection(for: model)?.credentialRevision
            choice.approved = [id]
            choice.lookup = !model.kind.isLocal
            selection = choice
        }
        // The original initiator and locale are provenance. No source model,
        // old selection, cloud use, preference or unrelated target is copied.
        // Mail belongs to the workspace server. Its vault principal need not
        // be a currently paired desktop and must never be used as one.
        let targetDevice = record.proposal.action == .markRead ? nil : source.device
        let input = NewMessage(text: message.text, modelID: model.id, approveCloud: !model.kind.isLocal,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                               targetDevice: targetDevice, senderDescription: pin.deviceTurn?.initiatorInfo,
                               componentTimeZone: pin.componentTimeZone, componentLocale: pin.componentLocale,
                               expectedRoute: confirmed)
        // Stage the frozen task separately. A denied action still leaves a
        // visible delivery, with neither a partial Run nor an orphaned request.
        var candidate = self
        try candidate.enqueueMessage(message, input: input, replyID: record.targetTaskID, deviceID: record.deviceID,
                                     scope: resolve(chat), model: model, hostInfo: .current, handoff: record)
        if case .markRead = record.proposal.action {
            guard let request = candidate.context.requests[record.targetTaskID],
                  (try? MailHandoff.authorize(record, request: request, in: candidate)) != nil
            else { return .needsAuthorization }
        }
        if record.proposal.action.calendar {
            guard let id = source.binding, let binding = bindings?.first(where: { $0.id == id }),
                  let package = installed?[binding.component], let basis = candidate.context.requests[record.targetTaskID]?.basis,
                  basis.allows(binding, package: package),
                  let actions = try? ComponentContextRead.available(binding, package: package, state: candidate,
                                                                     basis: basis, offset: 0),
                  Set(["list", "schedule", "commit"]).isSubset(of: Set(actions.map(\.id))) else {
                return .needsAuthorization
            }
        }
        self = candidate
        return .delivered
    }
}
