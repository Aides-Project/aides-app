import AidesCore
import Foundation
import Vapor
@testable import AidesServer

// Only fixtures can seed a legacy delivery. Nothing in the application issues
// a transfer from a message, a source selection, or a destination alone.
extension OperationGateway {
    struct HandoffNeedsReview: Error {}

    /// One commit owns destination selection, both messages, and the optional
    /// new task. The caller is already the worker holding the serial queue.
    func deliverHandoff(_ proposal: AreaHandoffProposal, claim: ClaimedReply,
                        store: StateStore<ServerState>, renameTo: String? = nil) async throws -> UUID {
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
            let chinese = pin.componentLocale?.lowercased().hasPrefix("zh") == true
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
            if let renameTo {
                guard case .rename(let digest) = proposal.action,
                      try TaskBasis.fingerprint(renameTo) == digest else { throw Denied() }
                state.handoffs?.renameArguments[proposal.taskID] = renameTo
            }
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
            return record.id
        }
    }

}

extension ServerState {
    /// An explicit, invalid destination must never fall back to the inbox.
    mutating func handoffDestination(area: UUID, project: UUID?, preferred: UUID?, chinese: Bool) throws -> Int {
        try requireArea(area)
        guard let workspaceID, try chatArea(area, projectID: project) == area else {
            throw StorageError("Review the destination Area and project.")
        }
        func destination(_ id: UUID) throws -> Int {
            let matches = app.chats.indices.filter { app.chats[$0].id == id }
            guard matches.count == 1, let index = matches.first, app.chats[index].role == .task,
                  app.chats[index].archivedAt == nil, app.chats[index].projectID == project,
                  try resolve(app.chats[index]).areaID == area else {
                throw Abort(.conflict, reason: "Choose an active chat in the destination Area and project.")
            }
            return index
        }
        if let preferred { return try destination(preferred) }
        if handoffs == nil { handoffs = .init() }
        let matches: (AreaHandoffStore.Destination) -> Bool = {
            $0.workspace == workspaceID && $0.area == area && $0.project == project
        }
        if let inbox = handoffs?.destinations.first(where: matches) {
            if let index = try? destination(inbox.chat) { return index }
            handoffs?.destinations.removeAll(where: matches)
        }
        let chat = Chat(title: chinese ? "来自其他领域" : "From other Areas", role: .task,
                        projectID: project, areaID: area)
        app.chats.append(chat)
        handoffs?.destinations.append(.init(workspace: workspaceID, area: area, project: project, chat: chat.id))
        return app.chats.count - 1
    }
}

extension AreaHandoffProposal {
    /// Called again **inside** the delivery transaction. Even a still valid
    /// locator is insufficient if another candidate appeared after search.
    func validate(claim: ClaimedReply, in state: ServerState, gateway: OperationGateway) throws {
        guard searchRevision == state.app.revision, claim.run.handoffID == nil,
              state.handoff(forTargetTask: taskID) == nil, ordinal == 0, taskID == claim.run.id,
              attemptID == claim.owner.attemptID, origin == claim.origin,
              let model = state.app.models.first(where: { $0.id == claim.run.modelID }),
              let pin = state.context.requests[taskID], pin.deviceID == device, pin.handoffDigest == nil,
              pin.projectWork == nil, pin.deviceTurn?.clarify != true,
              state.agentReceipts(taskID).isEmpty, state.consumedLookups(for: taskID) == 0,
              state.context.mail[taskID] == nil, state.pendingChatAttachments?[taskID] == nil,
              let chat = state.app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
              pin.accepts(try state.resolve(chat)) else { throw OperationGateway.Denied() }
        try claim.validate(in: state, model: model)
        let scope = try gateway.policy.scope(for: pin, in: state)
        guard scope.workspace == source.workspace, scope.area != targetAreaID, scope.origin == origin,
              source.area == targetAreaID, source.project == projectID, source.kind == action.kind,
              scope.attempt == attemptID, pin.selection?.handoffChatID == targetChatID,
              pin.selection?.workspaceSources?.isEmpty != false || pin.selection?.workspaceSources == [source]
        else { throw OperationGateway.Denied() }
        if let targetChatID {
            guard let target = state.app.chats.first(where: { $0.id == targetChatID && $0.archivedAt == nil }),
                  target.role == .task, target.projectID == projectID,
                  try state.resolve(target).areaID == targetAreaID else { throw OperationGateway.Denied() }
        }
        try state.validateHandoffSource(self, for: pin)
    }
}

extension TurnSelection {
    static func legacyLookup(_ model: ModelProfile, in state: ServerState) -> Self {
        var selection = Self(revision: state.contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        selection.connectionID = state.app.cloudConnection(for: model)?.id
        selection.credentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
        return selection
    }
}

extension OperationGateway {
    func legacyProposal(claim: ClaimedReply, in state: ServerState, source: WorkspaceSource,
                        action: AreaHandoffAction) throws -> AreaHandoffProposal {
        guard let pin = state.context.requests[claim.run.id], let owner = source.area else { throw Denied() }
        let proposal = AreaHandoffProposal(source: source, targetAreaID: owner, projectID: source.project,
            targetChatID: pin.selection?.handoffChatID, ordinal: 0, action: action,
            origin: claim.origin, device: pin.deviceID, taskID: claim.run.id, attemptID: claim.owner.attemptID,
            searchRevision: state.app.revision)
        try proposal.validate(claim: claim, in: state, gateway: self)
        return proposal
    }

    private func legacySource(claim: ClaimedReply, in state: ServerState, id: UUID, query: String,
                              kind: WorkspaceSourceKind, position: String? = nil) async throws -> WorkspaceSource {
        guard let pin = state.context.requests[claim.run.id], claim.run.handoffID == nil,
              let chat = state.app.chats.first(where: { $0.id == claim.chatID }) else { throw Denied() }
        let draft = OptionsRequest(chat)
        let request = WorkspaceSearchRequest(workspace: pin.scope.workspaceID, draft: draft, query: query,
                                             area: nil, kind: kind, limit: 40)
        let page = try await searchWorkspace(request, caller: .page(device: pin.deviceID, draft: draft), in: state)
        let entries = page.hits.map(\.source).filter { $0.id == id && (position == nil || $0.position == position) }
        guard entries.count == 1, let chosen = entries.first else { throw Denied() }
        return chosen
    }

    func ruleHandoff(claim: ClaimedReply, in state: ServerState, rule: UUID? = nil) async throws -> AreaHandoffProposal {
        guard rule != nil || state.components.rules.count == 1,
              let id = rule ?? state.components.rules.keys.first,
              let name = state.components.rules[id]?["name"]?.stringValue else { throw Denied() }
        let source = try await legacySource(claim: claim, in: state, id: id, query: name, kind: .rule)
        return try legacyProposal(claim: claim, in: state, source: source, action: .pauseRule)
    }

    func calendarHandoff(claim: ClaimedReply, in state: ServerState, dataset: UUID,
                         position: String? = nil) async throws -> AreaHandoffProposal {
        let source = try await legacySource(claim: claim, in: state, id: dataset, query: "项目例会",
                                            kind: .record, position: position)
        return try legacyProposal(claim: claim, in: state, source: source, action: .shiftEvent(minutes: 30))
    }
}
