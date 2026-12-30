import AidesCore
import Foundation
import Vapor

extension AreaChange {
    /// This is the complete mapping from the reviewed form. Neither the
    /// user's accompanying prose nor a model action can supply arguments.
    func handoffAction() throws -> AreaHandoffAction {
        switch self {
        case .shiftEvent(let minutes):
            guard (-720...720).contains(minutes), minutes != 0 else { throw OperationGateway.Denied() }
            return .shiftEvent(minutes: minutes)
        case .rename(let name):
            guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "/\\:"))) == nil,
                  CloudBoundary.classify(name) != .credential else { throw OperationGateway.Denied() }
            return .rename(nameDigest: try TaskBasis.fingerprint(name))
        case .pauseRule: return .pauseRule
        case .markRead: return .markRead
        }
    }
}

extension ServerState {
    /// A signed hit advertises a request for review, never an execution
    /// grant. Arbitrary dataset rows, folders and external accounts do
    /// not become calendar entries, movable host files or mail messages.
    func areaChangeAction(for source: WorkspaceSource) -> HandoffNotice.Action? {
        guard source.area != nil, source.intervalOnly == nil,
              [.record, .external, .rule, .file].contains(source.kind),
              (try? validateWorkspaceSource(source)) != nil else { return nil }
        switch source.kind {
        case .record:
            guard source.binding != nil, source.generation != nil,
                  (try? RecordWorkspaceAdapter.calendarEvent(source, in: self)) != nil else { return nil }
            return .shiftEvent
        case .external: return ExternalWorkspaceAdapter.isMail(source) ? .markRead : nil
        case .rule:
            guard source.project == nil, let raw = components.rules[source.id],
                  let rule = try? automation(raw), rule.enabled, rule.status != .revoked else { return nil }
            return .pauseRule
        case .file:
            guard let file = try? WorkspaceFileGrant.resolve(source, in: self), file.provider == .host,
                  file.account == nil, let settings = components.settings[file.binding.id],
                  let grants = try? HostFileSelection.grants(settings),
                  let input = grants["source"], let output = grants["output"],
                  input.actions.isSuperset(of: ["list", "move"]), input.pin.name == nil, output.pin.name == nil,
                  output.actions == ["create"], input.pin.identity == output.pin.identity,
                  input.pin.root.path.utf8.elementsEqual(output.pin.root.path.utf8)
            else { return nil }
            return .rename
        default: return nil
        }
    }

    /// Admission and delivery share the same check. A selected source on
    /// its own remains read-only. An explicit missing destination is never
    /// silently replaced by a new inbox.
    func validateAreaChange(_ selection: TurnSelection, scope: ResolvedScope, model: ModelProfile) throws {
        let invalid = Abort(.conflict, reason: "Review the source, requested change and destination in the owning Area.")
        guard selection.lookup, let change = selection.areaChange, selection.revision == scope.revision,
              selection.modelID == model.id, selection.connectionID == model.connectionID,
              selection.credentialRevision == app.cloudConnection(for: model)?.credentialRevision,
              selection.subagents != true, selection.sharedSubagentInput == nil, selection.delivery == nil,
              selection.messageOnly != true, selection.selectedOnly != true, selection.approvePreference != true,
              selection.reviewedInterval == nil, selection.reference == nil, selection.skill == nil,
              selection.agentTools == nil, selection.chatBrowse == nil, selection.preferredName == nil,
              selection.documents.isEmpty, selection.approved.isEmpty, selection.record == nil,
              selection.approveRecord != true, selection.reportCanvas == nil, selection.analysisConnector == nil,
              selection.analysisDocuments == nil, selection.canvasSummary == nil, selection.canvasRevision == nil,
              let sources = selection.workspaceSources, sources.count == 1, let source = sources.first,
              let area = source.area, source.intervalOnly == nil, source.workspace == scope.workspaceID,
              area != scope.areaID, let action = try? change.handoffAction(), action.kind == source.kind,
              model.kind.isLocal || (!source.localOnly && [.record, .rule].contains(source.kind)),
              app.chats.contains(where: { $0.id == scope.chatID && $0.archivedAt == nil && $0.role == .task })
        else { throw invalid }
        do {
            guard let available = areaChangeAction(for: source) else { throw invalid }
            if let id = selection.handoffChatID {
                try requireWorkspaceOwner(area: area, project: source.project, chat: id)
                guard let target = app.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
                      target.role == .task, target.projectID == source.project, try resolve(target).areaID == area
                else { throw invalid }
            }
            switch (change, available) {
            case (.markRead, .markRead), (.pauseRule, .pauseRule), (.shiftEvent, .shiftEvent), (.rename, .rename): break
            default: throw invalid
            }
        } catch { throw invalid }
    }
}

extension OperationGateway {
    /// The source run finishes here, before any model or component call.
    /// Only host-generated receipt text is posted to the destination. A
    /// separate destination claim and a later review authorize the effect.
    func deliverAreaChange(_ claim: ClaimedReply, model: ModelProfile, store: StateStore<ServerState>) async throws {
        try await store.update { state in
            try Task.checkCancellation()
            let index = try claim.index(in: state)
            try claim.validate(in: state, model: model)
            guard let pin = state.context.requests[claim.run.id], pin.basis?.selectionPolicy == AppState.currentInputPolicy,
                  pin.permitsOriginalHandoff, claim.run.submissionID != nil, !claim.isHomeResearch,
                  pin.pendingQuestion == nil, pin.handoffDigest == nil, claim.run.handoffID == nil,
                  pin.projectWork == nil, pin.deviceTurn?.clarify != true, pin.deviceTurn?.target == nil,
                  pin.sensitiveReply == nil, claim.run.cloudPreferenceRevision == nil,
                  state.handoff(forTargetTask: claim.run.id) == nil,
                  state.handoffs?.records.values.contains(where: { $0.sourceMessageID == claim.origin }) != true,
                  state.agentReceipts(claim.run.id).isEmpty, state.context.mail[claim.run.id] == nil,
                  state.pendingChatAttachments?[claim.run.id] == nil,
                  !state.context.calls.values.contains(where: { $0.taskID == claim.run.id }),
                  let selection = pin.selection, let change = selection.areaChange,
                  let source = selection.workspaceSources?.first, let area = source.area,
                  let sender = state.app.chats.firstIndex(where: { $0.id == claim.chatID }),
                  !state.app.chats[sender].messages.contains(where: { $0.id == claim.run.id })
            else { throw Denied() }
            let scope = try policy.scope(for: pin, in: state)
            guard scope.workspace == source.workspace, scope.origin == claim.origin,
                  scope.attempt == claim.owner.attemptID, pin.accepts(try state.resolve(state.app.chats[sender]))
            else { throw Denied() }
            try state.validateAreaChange(selection, scope: pin.scope, model: model)
            let proposal = AreaHandoffProposal(source: source, targetAreaID: area, projectID: source.project,
                targetChatID: selection.handoffChatID, ordinal: 0, action: try change.handoffAction(),
                origin: claim.origin, device: pin.deviceID, taskID: claim.run.id, attemptID: claim.owner.attemptID)
            try state.validateHandoffSource(proposal, for: pin)
            let accepted = try claim.run.acceptedInput(in: state.app.chats[sender], request: pin)
            let chinese = pin.componentLocale?.lowercased().hasPrefix("zh") == true
            let target = try state.handoffDestination(area: area, project: source.project,
                                                       preferred: selection.handoffChatID, chinese: chinese)
            let detail = chinese ? "来自其他领域的修改请求" : "Change requested from another Area"
            let message = Message(ServerState.HandoffDisplay.text(detail, chinese: chinese), role: .user)
            let receipt = Message(chinese ? "已将请求送达归属领域，等待处理。" : "Request delivered to the owning Area. Awaiting action.",
                                  role: .assistant, id: claim.run.id)
            let now = Date()
            let record = AreaHandoffRecord(id: UUID(), workspaceID: source.workspace, sourceAreaID: pin.scope.areaID,
                sourceChatID: claim.chatID, targetChatID: state.app.chats[target].id, targetMessageID: message.id,
                targetTaskID: UUID(), proposal: proposal, createdAt: now, updatedAt: now, status: .delivered)
            if state.handoffs == nil { state.handoffs = .init() }
            if case .rename(let name) = change { state.handoffs?.renameArguments[pin.taskID] = name }
            state.handoffs?.records[record.id] = record
            state.app.chats[target].messages.append(message)
            state.app.chats[sender].messages.insert(receipt, at: accepted.index + 1)
            state.transitionRun(at: index, to: .completed)
            state.runs[index].updatedAt = now
            var trace = ContextTrace()
            trace.restricted = true
            trace.completedAtRevision = state.app.revision + 1
            state.context.traces[pin.taskID] = trace
            let status = try state.admitHandoff(record, target: target, confirmed: nil)
            state.handoffs?.records[record.id]?.status = status
            state.context.replyRevision = nil
            try Task.checkCancellation()
            state.revise()
        }
    }
}
