import AidesCore
import Foundation

/// A nil chat ID is the wire representation of a *chosen* inbox. In
/// the editor, no destination and an explicit inbox are distinct.
enum AreaChangeDestination: Hashable {
    case inbox
    case chat(UUID)

    var chatID: UUID? {
        if case let .chat(id) = self { return id }
        return nil
    }
}

extension AreaChange {
    var operation: HandoffNotice.Action {
        switch self {
        case .shiftEvent: .shiftEvent
        case .rename: .rename
        case .markRead: .markRead
        case .pauseRule: .pauseRule
        }
    }

    func valid(for source: WorkspaceSource) -> Bool {
        guard operation.supports(source.kind) else { return false }
        switch self {
        case let .shiftEvent(minutes):
            return (-720...720).contains(minutes) && minutes != 0
        case let .rename(name):
            guard name == name.trimmed, ModelContent.classify(name) != .credential else { return false }
            do { try ComponentFilePin.validate(name); return true } catch { return false }
        case .markRead, .pauseRule: return true
        }
    }
}

extension HandoffNotice.Action {
    func supports(_ kind: WorkspaceSourceKind) -> Bool {
        switch (self, kind) {
        case (.shiftEvent, .record), (.rename, .file), (.markRead, .external), (.pauseRule, .rule): true
        default: false
        }
    }
}

extension TurnSelection {
    var requestsChange: Bool { areaChange != nil || handoffChatID != nil }

    var changeSource: WorkspaceSource? {
        guard let areaChange, let sources = workspaceSources, sources.count == 1,
              let source = sources.first, source.intervalOnly == nil, source.confirmedChatStart == nil,
              areaChange.valid(for: source), WorkspaceLookup.wellFormed(source) else { return nil }
        var exact = TurnSelection(revision: revision)
        exact.modelID = modelID
        exact.connectionID = connectionID
        exact.credentialRevision = credentialRevision
        exact.preferenceRevision = preferenceRevision
        exact.workspaceSources = sources
        exact.areaChange = areaChange
        exact.handoffChatID = handoffChatID
        return ChatReviewBaseline(exact).matches(self) ? source : nil
    }
}

/// A local guard for this editor choice only. No approval is persisted,
/// carried in the message text, or reconstructed from the destination.
struct ChatAreaChangeDraft {
    let id = UUID()
    let target: ChatTurnTarget
    let title: String
    let baseline: ChatReviewBaseline
}

@MainActor
extension Workspace {
    func hasChange(in id: UUID) -> Bool {
        changeDraftIDs[id] != nil || turnSelections[id]?.requestsChange == true
    }

    func removeChange(in id: UUID) {
        let staged = changeDraftIDs.removeValue(forKey: id) != nil
        changeDrafts[id] = nil
        guard var choice = turnSelections[id] else { return }
        if staged {
            // Another editor may have dropped the typed fields. Never
            // release the signed source as an ordinary reference.
            choice.workspaceSources = nil
            choice.reviewedInterval = nil
        }
        choice.removeLegacyHandoff()
        turnSelections[id] = choice.hasChoices ? choice : nil
    }

    private func currentChangeTarget(_ target: ChatTurnTarget) -> Bool {
        let id = target.chatID
        guard let chat = state.chats.first(where: { $0.id == id }), chat.archivedAt == nil,
              chat.role == .task, chat.modelID == target.route.modelID,
              chatRoutesSeen[id] == target.route, !hasRetiredName(in: id), !hasRetiredSources(in: id),
              canUseMessageOnly(in: id, attached: false), draftApprovals[id] == nil,
              let model = state.chatModels.first(where: { $0.id == chat.modelID }) else { return false }
        return target.sameReview(as: ChatTurnTarget(self, chat: chat, model: model))
    }

    func offersChange(hit: WorkspaceSearchHit, target: ChatTurnTarget, options: ContextOptions) -> Bool {
        let source = hit.source
        return acceptsCurrentInput && options.areaChangeVersion == 1 && options.supportsWorkspaceSearch == true &&
            hit.areaChangeAction?.supports(source.kind) == true && source.workspace == target.workspaceID &&
            (target.route.kind.isLocal || !source.localOnly) && source.intervalOnly == nil &&
            source.confirmedChatStart == nil && WorkspaceLookup.wellFormed(source) &&
            WorkspaceLookup.isCrossAreaResource(source, from: target.area) &&
            WorkspaceLookup.owns(source, in: state) && currentChangeTarget(target) &&
            target.revision == state.revision && pendingSubmission(in: target.chatID) == nil &&
            !hasChange(in: target.chatID) && turnSelections[target.chatID] == nil
    }

    func stageAreaChange(hit: WorkspaceSearchHit, action: AreaChange, destination: AreaChangeDestination,
                         target: ChatTurnTarget, options: ContextOptions) -> Bool {
        guard !isWorking, offersChange(hit: hit, target: target, options: options),
              hit.areaChangeAction == action.operation else { return false }
        var selection = target.initialSelection(options.revision)
        selection.workspaceSources = [hit.source]
        selection.areaChange = action
        selection.handoffChatID = destination.chatID
        guard target.accepts(selection, in: options),
              WorkspaceLookup.available(selection, from: target.area, in: state) else { return false }
        let id = target.chatID
        let draft = ChatAreaChangeDraft(target: target, title: hit.title, baseline: .init(selection))
        turnSelections[id] = selection
        changeDraftIDs[id] = draft.id
        changeDrafts[id] = draft
        return true
    }

    func currentChange(in id: UUID) -> ChatAreaChangeDraft? {
        guard let draft = changeDrafts[id], changeDraftIDs[id] == draft.id,
              let selection = turnSelections[id], draft.baseline.matches(selection),
              currentChangeTarget(draft.target),
              WorkspaceLookup.available(selection, from: draft.target.area, in: state) else { return nil }
        return draft
    }

    func checkChange(in id: UUID, from source: UUID, choice: UUID?, selection: TurnSelection?,
                     route: ChatModelRoute) throws -> ChatAreaChangeDraft? {
        guard choice != nil || selection?.requestsChange == true || hasChange(in: source) || hasChange(in: id)
        else { return nil }
        guard source == id, let choice, let draft = currentChange(in: id), choice == draft.id,
              !isPreview, draft.target.route == route, draft.baseline.matches(selection)
        else { throw ServerError.response(status: 409, message: WorkspaceLookup.unavailableRequest) }
        return draft
    }
}
