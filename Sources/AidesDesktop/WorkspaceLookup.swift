import AidesCore
import Foundation

/// Only the host can validate the signature and authorize access. The client
/// rejects malformed, stale and unsupported selections before offering Send.
enum WorkspaceLookup {
    static let maximumSources = 8

    static var unavailableRequest: String {
        ccText("You can’t request changes in another Area here. Remove this choice before sending. It won’t become a reference.",
               "无法从这里请求跨领域更改。请移除此选择后再发送。系统不会自动改为引用。")
    }

    static func accepts(_ selection: TurnSelection, in options: ContextOptions,
                        workspace: UUID?, local: Bool) -> Bool {
        if selection.requestsChange {
            guard options.areaChangeVersion == 1, selection.changeSource != nil else { return false }
        }
        guard let sources = selection.workspaceSources else { return selection.reviewedInterval == nil }
        let validSize: Bool
        if let range = selection.reviewedInterval {
            validSize = !local && options.supportsReviewedInterval == true &&
                (!range.shortSelection || options.supportsShortInterval == true) &&
                (range.confirmedStart == nil || options.supportsConfirmedStart == true) && selection.validIntervalPicks
        } else {
            validSize = (1...maximumSources).contains(sources.count) && sources.allSatisfy { $0.intervalOnly == nil }
        }
        guard options.supportsWorkspaceSearch == true, let workspace,
              validSize, Set(sources).count == sources.count,
              selection.analysisDocuments == nil, selection.canvasRevision == nil,
              selection.canvasSummary == nil, selection.record == nil, selection.approveRecord != true
        else { return false }
        return sources.allSatisfy { source in
            source.workspace == workspace && (local || !source.localOnly) && wellFormed(source)
        }
    }

    static func wellFormed(_ source: WorkspaceSource) -> Bool {
        guard source.version >= 0, source.position.utf8.count <= 4096,
              (1...256).contains(source.fingerprint.utf8.count),
              source.signature.utf8.count == 44, let tag = Data(base64Encoded: source.signature),
              tag.count == 32, tag.base64EncodedString() == source.signature else { return false }
        return true
    }

    static func owns(_ source: WorkspaceSource, in state: AppState) -> Bool {
        if let area = source.area, !state.areas.contains(where: { $0.id == area }) { return false }
        if let project = source.project,
           !state.projects.contains(where: { $0.id == project && $0.areaID == source.area }) { return false }
        if let chat = source.chat {
            return state.chats.contains { $0.id == chat && sameScope($0, source) }
        }
        return true
    }

    private static func sameScope(_ chat: Chat, _ source: WorkspaceSource) -> Bool {
        chat.archivedAt == nil && chat.projectID == source.project &&
            (chat.areaID == source.area || (chat.areaID == nil && chat.projectID != nil))
    }

    static func isCrossAreaResource(_ source: WorkspaceSource, from area: UUID?) -> Bool {
        source.area != nil && source.area != area && [.rule, .record, .file, .external].contains(source.kind)
    }

    static func destinations(for source: WorkspaceSource, from area: UUID?, in state: AppState) -> [Chat] {
        guard isCrossAreaResource(source, from: area), owns(source, in: state) else { return [] }
        return state.chats.filter { $0.role == .task && sameScope($0, source) }
    }

    static func available(_ selection: TurnSelection, from area: UUID?, in state: AppState) -> Bool {
        if selection.requestsChange {
            guard let source = selection.changeSource, isCrossAreaResource(source, from: area),
                  owns(source, in: state) else { return false }
            guard let id = selection.handoffChatID else { return true }
            return destinations(for: source, from: area, in: state).contains { $0.id == id }
        }
        if let interval = selection.reviewedInterval {
            guard selection.validIntervalPicks, interval.route.available(in: state),
                  let current = state.chats.first(where: { $0.id == interval.chat }),
                  interval.start(in: current) != nil else { return false }
        }
        if let grant = selection.chatBrowse {
            // This is also called on each composer edit. Validate the full
            // digest at review and submission, not on every keystroke.
            guard grant.reviewer == state.settings.reviewModelID, selection.permitsChatBrowse else { return false }
            return grant.chats.allSatisfy { choice in
                guard let chat = state.chats.first(where: { $0.id == choice.chat }),
                      chat.archivedAt == nil, chat.role == .task,
                      let first = chat.messages.firstIndex(where: { $0.id == choice.firstUser }),
                      choice.turns <= (chat.messages.count - first) / 2 else { return false }
                return chat.messages[first + choice.turns * 2 - 1].id == choice.lastReply
            }
        }
        guard let sources = selection.workspaceSources else { return true }
        return !sources.isEmpty && sources.allSatisfy {
            (selection.reviewedInterval != nil || $0.intervalOnly == nil) && owns($0, in: state)
        }
    }

    /// Called only for an explicit reference action. No optional ticket
    /// or empty destination can select this path on behalf of a change.
    static func reference(_ source: WorkspaceSource, to selection: TurnSelection,
                          from area: UUID?, in state: AppState) -> TurnSelection? {
        guard !selection.requestsChange, !selection.stagesHostTools, selection.reviewedInterval == nil,
              source.intervalOnly == nil, wellFormed(source) else { return nil }
        var copy = selection
        if let prior = selection.workspaceSources {
            guard !prior.isEmpty else { return nil }
            if !prior.contains(source) {
                // Add only explicit message picks from the same conversation.
                // Never replace another revision or expand a change request.
                guard source.kind == .message, let chat = source.chat,
                      prior.count < maximumSources, prior.allSatisfy({
                          $0.kind == .message && $0.chat == chat && $0.workspace == source.workspace &&
                          $0.area == source.area && $0.project == source.project &&
                          $0.id != source.id && wellFormed($0)
                      }) else { return nil }
                copy.workspaceSources = prior + [source]
            }
        } else {
            copy.workspaceSources = [source]
        }
        guard available(copy, from: area, in: state) else { return nil }
        return copy
    }
}

extension TurnSelection {
    /// A legacy handoff always bound a single workspace source. Keep
    /// unrelated choices, never re-purpose the handoff's source as a pick.
    mutating func removeLegacyHandoff() {
        guard requestsChange else { return }
        areaChange = nil
        handoffChatID = nil
        workspaceSources = nil
        reviewedInterval = nil
    }

    mutating func removeWorkspaceSource(_ source: WorkspaceSource) {
        guard workspaceSources?.contains(source) == true else { return }
        if requestsChange { return removeLegacyHandoff() }
        if reviewedInterval != nil {
            reviewedInterval = nil
            workspaceSources = nil
            return
        }
        workspaceSources?.removeAll { $0 == source }
        if workspaceSources?.isEmpty == true { workspaceSources = nil }
    }
}

extension ReviewedInterval {
    func summary(in chat: Chat) -> String {
        guard let index = start(in: chat) else {
            return ccText("Review conversation range again", "请重新核对对话范围")
        }
        let lower = chat.messages.prefix(index).filter { $0.role == .user }.count + 1
        let upper = lower + ids.count / 2 - 1
        if lower == upper {
            return ccText("Only turn \(lower) from this chat", "仅本聊天第 \(lower) 轮")
        }
        return ccText("This chat, turns \(lower)–\(upper)", "本聊天第 \(lower) 至 \(upper) 轮")
    }
}
