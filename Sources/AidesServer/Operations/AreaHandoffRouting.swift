import AidesCore
import Foundation

extension OperationGateway {
    /// No side effects. Only a current, unique candidate matching the user's
    /// own parameters can become a proposal. Never search external providers
    /// speculatively or accept a partial page as proof of uniqueness.
    func proposeHandoff(claim: ClaimedReply, in state: ServerState, host: Host? = nil,
                        store: StateStore<ServerState>? = nil) async throws -> AreaHandoffProposal? {
        typealias Issue = AreaHandoffIntent.Issue
        guard claim.run.handoffID == nil, state.handoff(forTargetTask: claim.run.id) == nil else {
            throw OperationGateway.Denied()
        }
        guard let pin = state.context.requests[claim.run.id], pin.handoffDigest == nil,
              pin.projectWork == nil, pin.selection?.analysisDocuments == nil,
              pin.selection?.canvasSummary == nil, pin.selection?.canvasRevision == nil,
              pin.selection?.analysisConnector == nil, pin.selection?.reportCanvas == nil,
              state.agentReceipts(claim.run.id).isEmpty, state.consumedLookups(for: claim.run.id) == 0,
              let chat = state.app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil })
        else { return nil }
        let selected = pin.selection?.workspaceSources ?? []
        let targetID = pin.selection?.handoffChatID
        guard targetID != nil || !selected.isEmpty ||
                state.app.areas.contains(where: { $0.id != pin.scope.areaID }) else { return nil }
        let input = try claim.run.acceptedInput(in: chat, request: pin).message
        guard let intent = try AreaHandoffIntent.parse(input.text, areas: state.app.areas) else {
            if targetID != nil { throw Issue.incomplete }
            return nil
        }
        let scope = try policy.scope(for: pin, in: state)
        guard claim.owner.attemptID == scope.attempt, scope.origin == claim.origin,
              scope.workspace == claim.owner.workspaceID else { throw ObsoleteAttempt() }
        guard selected.count <= 1 else { throw Issue.ambiguous }
        var area = intent.area
        if let source = selected.first {
            guard source.kind == intent.action.kind, let owner = source.area, area == nil || area == owner else {
                throw Issue.target
            }
            try state.validateHandoffSource(source, for: pin)
            area = owner
        }
        if let targetID {
            guard let target = state.app.chats.first(where: { $0.id == targetID && $0.archivedAt == nil }),
                  target.role == .task, let owner = try state.resolve(target).areaID,
                  owner != scope.area, area == nil || owner == area else { throw Issue.target }
            area = owner
        }
        if let area, area == scope.area { return nil }
        if area == nil {
            // A bare file or mail operation belongs to the existing local
            // flow. Never send the phrase to other accounts for discovery.
            switch intent.action {
            case .markRead, .rename: return nil
            case .shiftEvent, .pauseRule, .addTravelEvent: break
            }
        }
        guard pin.permitsOriginalHandoff, pin.basis?.workspaceRead != nil, pin.deviceTurn?.clarify != true,
              state.pendingChatAttachments?[pin.taskID] == nil, state.context.mail[pin.taskID] == nil else {
            throw Issue.unavailable
        }
        try CloudBoundary.validate(input.text, local: pin.basis?.target.provider.isLocal == true)
        let source: WorkspaceSource
        if case .addTravelEvent = intent.action {
            guard selected.isEmpty, intent.area == area else { throw Issue.target }
            source = try TravelCalendarHandoff(intent: intent, request: pin, state: state).source
        } else if intent.deictic {
            guard let explicit = selected.first else { throw Issue.incomplete }
            source = explicit
        } else {
            let search = WorkspaceSearchRequest(workspace: scope.workspace, draft: OptionsRequest(chat),
                query: intent.query, area: area, kind: intent.action.kind, limit: 40)
            let page = try await searchWorkspace(search, caller: .handoff(pin), in: state, host: host, store: store)
            source = try intent.uniqueSource(in: page, selected: selected.first,
                                               state: state, reference: claim.run.createdAt)
        }
        guard let owner = source.area else { throw Issue.unavailable }
        if owner == scope.area { return nil }
        let proposal = AreaHandoffProposal(source: source, targetAreaID: owner, projectID: source.project,
            targetChatID: targetID, ordinal: 0, action: intent.action, origin: claim.origin, device: pin.deviceID,
            taskID: claim.run.id, attemptID: claim.owner.attemptID, searchRevision: state.app.revision)
        try proposal.validate(claim: claim, in: state, gateway: self)
        return proposal
    }
}

extension AreaHandoffIntent {
    func uniqueSource(in page: WorkspaceSearchPage, selected: WorkspaceSource?,
                      state: ServerState, reference: Date) throws -> WorkspaceSource {
        guard page.issues.isEmpty else { throw Issue.unavailable }
        guard page.nextCursor == nil, page.hits.count == page.total else { throw Issue.ambiguous }
        let matches = page.hits.compactMap { hit -> WorkspaceSource? in
            let source = hit.source
            guard source.kind == action.kind, area == nil || source.area == area,
                  selected == nil || selected == source else { return nil }
            if case .markRead = action, !ExternalWorkspaceAdapter.isMail(source) { return nil }
            if case .shiftEvent = action {
                guard let row = try? RecordWorkspaceAdapter.calendarEvent(source, in: state),
                      matchesCalendarEvent(row, reference: reference) else { return nil }
            } else {
                // A truncated title is not an identifier.
                guard hit.title.utf8.count < 256, hit.title.caseInsensitiveCompare(query) == .orderedSame else { return nil }
            }
            return source
        }
        guard matches.count <= 1 else { throw Issue.ambiguous }
        guard let only = matches.first else { throw Issue.unavailable }
        return only
    }
}
