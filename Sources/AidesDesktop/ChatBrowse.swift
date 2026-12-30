import AidesCore
import Foundation

/// A review request is distinct from the cloud requests in the browse budget.
struct ChatBrowseReviewer: Equatable, Sendable {
    let id: UUID
    let name, model: String

    init?(in state: AppState) {
        guard let id = state.settings.reviewModelID,
              let profile = state.models.first(where: { $0.id == id && $0.supportsLocalReview }) else { return nil }
        self.id = id
        self.name = profile.localPickerName
        self.model = profile.model
    }

    static func unchanged(_ reviewer: Self?, in state: AppState) -> Bool {
        reviewer?.id == state.settings.reviewModelID && reviewer == Self(in: state)
    }
}

/// A local snapshot for the review UI. Only the bound selection is serialized.
/// Never repair a stale grant by shortening it or dropping a missing chat.
struct ChatBrowseRange: Identifiable {
    let chat: Chat
    let selection: ChatBrowseSelection
    let start: Int
    let location: String
    var id: UUID { chat.id }
    var messages: ArraySlice<Message> { chat.messages[start..<(start + selection.turns * 2)] }

    init?(_ chosen: ChatBrowseSelection, in state: AppState) {
        guard let source = state.chats.first(where: { $0.id == chosen.chat }),
              source.archivedAt == nil, source.role == .task, chosen.turns > 0,
              ModelContent.classify(source.title) != .credential,
              ModelContent.classify(Self.location(of: source, in: state)) != .credential,
              let start = source.messages.firstIndex(where: { $0.id == chosen.firstUser }),
              chosen.turns <= (source.messages.count - start) / 2,
              source.messages[start + 2 * chosen.turns - 1].id == chosen.lastReply,
              source.messages[start..<(start + 2 * chosen.turns)].allSatisfy({
                  $0.text.utf8.count <= 20_000 && ModelContent.classify($0.text) != .credential
              }),
              ChatBrowseSelection(chat: source, firstUser: chosen.firstUser, lastReply: chosen.lastReply,
                                  in: state) == chosen else { return nil }
        self.chat = source
        self.start = start
        self.selection = chosen
        self.location = Self.location(of: source, in: state)
    }

    var label: String {
        let first = chat.messages[..<start].count(where: { $0.role == .user }) + 1
        let last = first + selection.turns - 1
        let count = selection.turns * 2
        if first == last { return ccText("Exchange \(first) · 2 messages", "第 \(first) 轮 · 2 条消息") }
        return ccText("Exchanges \(first)–\(last) · \(count) messages", "第 \(first)–\(last) 轮 · \(count) 条消息")
    }

    static func location(of chat: Chat, in state: AppState) -> String {
        let project = state.projects.first { $0.id == chat.projectID }
        let area = state.areas.first { $0.id == (project?.areaID ?? chat.areaID) }
        return [area?.name ?? ccText("No area", "未归属区域"), project?.name]
            .compactMap { $0 }.joined(separator: " / ")
    }
}

extension ChatBrowseGrant {
    var totalTurns: Int { chats.reduce(0) { $0 + $1.turns } }
    var desktopLabel: String {
        ccText("Browse \(chats.count) chats · \(totalTurns) exchanges", "浏览 \(chats.count) 个聊天 · \(totalTurns) 轮问答")
    }

    func ranges(in state: AppState) -> [ChatBrowseRange]? {
        guard valid else { return nil }
        var result: [ChatBrowseRange] = []
        for choice in chats {
            guard let range = ChatBrowseRange(choice, in: state) else { return nil }
            result.append(range)
        }
        return result
    }
}

extension TurnSelection {
    var stagesHostTools: Bool { agentTools != nil || chatBrowse != nil }

    /// The lookup bit belongs only to this grant. It must not survive removal
    /// as a general workspace lookup permission.
    func selectingChats(_ chats: [ChatBrowseSelection], offer: AgentToolOffer) -> Self? {
        guard agentTools == nil, chatBrowse?.offer == offer || (chatBrowse == nil && !hasChoices) else { return nil }
        var next = self
        next.chatBrowse = chats.isEmpty ? nil : ChatBrowseGrant(offer: offer, chats: chats)
        next.lookup = !chats.isEmpty
        guard chats.isEmpty || next.permitsChatBrowse else { return nil }
        return next
    }
}

extension ChatTurnTarget {
    func reviewedChats(_ grant: ChatBrowseGrant, in state: AppState) -> [ChatBrowseRange]? {
        guard let ranges = grant.ranges(in: state) else { return nil }
        if route.kind == .chatGPT, ranges.count == 1, let only = ranges.first, only.chat.id == chatID,
           only.messages.contains(where: { $0.text.utf8.count > 4096 }) { return nil }
        return ranges
    }

    @MainActor func verifiedChatBrowse(in workspace: Workspace, options: ContextOptions) -> AgentToolOffer? {
        guard route.kind == .openAI || route.kind == .chatGPT, let offer = options.chatBrowse,
              verifiesAgentToolOffer(offer, in: workspace) else { return nil }
        return offer
    }
}
