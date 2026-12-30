import AidesCore
import Foundation

/// One pass, constructed anew inside the validator or gateway from
/// its immutable snapshot. Preserve first-match
/// semantics even for an ambiguous input/reply ID. Only the current chat's
/// message IDs are indexed. No locations are carried to a later check.
struct CurrentChatPositions: Sendable {
    static func applies(_ request: ContextRequest) -> Bool {
        request.basisVersion == 13 && request.basis?.target.provider == .chatGPT &&
            request.selection?.permitsChatBrowse == true &&
            request.selection?.chatBrowse?.chats.map(\.chat) == [request.scope.chatID]
    }

    @TaskLocal static var current: CurrentChatPositions?
    private let chat: UUID
    private let copies: ServerState.EchoPass
    private var runSlots = [UUID:Int]()
    private var messageSlots = [UUID:Int]()
    private var replySlots = [UUID:Int]()

    init?(_ state: ServerState, chat id: UUID?, count: Int) {
        guard count >= 32, let id,
              let selected = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil })
        else { return nil }
        chat = id
        copies = ServerState.EchoPass(state, chat: selected)
        for i in selected.messages.indices {
            let key = selected.messages[i].id
            if messageSlots[key] == nil { messageSlots[key] = i }
        }
        for i in state.runs.indices {
            let id = state.runs[i].id
            if messageSlots[id] != nil, replySlots[id] == nil { replySlots[id] = i }
            for key in [state.runs[i].inputMessageID, state.runs[i].id]
                where messageSlots[key] != nil && runSlots[key] == nil {
                runSlots[key] = i
            }
        }
    }

    // Only for an ordinary, unfiltered ancestor walk. Do not use
    // these results for a forward replay or a caller's omitted range.
    static func copies(in chat: Chat, state: ServerState) -> ServerState.EchoPass? {
        guard let current, current.chat == chat.id, current.copies.matches(state, chat: chat) else { return nil }
        return current.copies
    }

    static func runs(_ state: ServerState, id: UUID) -> ArraySlice<Run> {
        guard let i = current?.runSlots[id], state.runs.indices.contains(i)
        else { return state.runs[...] }
        return state.runs[i...i]
    }

    // A review is keyed only by the reply's run ID. Do not use the
    // input-or-reply table to resolve that narrower relation.
    static func replies(_ state: ServerState, id: UUID) -> ArraySlice<Run> {
        guard let i = current?.replySlots[id], state.runs.indices.contains(i)
        else { return state.runs[...] }
        return state.runs[i...i]
    }

    // Single, host-built short intervals only. The slot replaces the
    // firstIndex scan, never the comparison with the rebuilt interval.
    static func start(_ interval: ReviewedInterval, in chat: Chat) -> Int? {
        guard let current, current.chat == chat.id, interval.chat == chat.id,
              interval.ids.count == 2, interval.confirmedStart == nil
        else { return interval.start(in: chat) }
        guard let i = current.messageSlots[interval.ids[0]], i + 1 < chat.messages.count,
              ReviewedInterval(chat: chat, messages: chat.messages[i...(i+1)], route: interval.route) == interval
        else { return nil }
        return i
    }

    static func messages(_ chat: Chat, id: UUID) -> ArraySlice<Message> {
        guard current?.chat == chat.id, let i = current?.messageSlots[id], chat.messages.indices.contains(i)
        else { return chat.messages[...] }
        return chat.messages[i...i]
    }
}
