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
    private let snapshot: ServerState
    private var runSlots = [UUID:Int]()
    private var messageSlots = [UUID:Int]()
    private let saved: SavedMessageIndex?

    init?(_ state: ServerState, chat id: UUID?, count: Int, request: ContextRequest? = nil) {
        guard count >= 32, let id,
              let selected = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil })
        else { return nil }
        chat = id
        snapshot = state
        saved = request.map { SavedMessageIndex(in: selected, request: $0, state: state) }
        for i in selected.messages.indices {
            let key = selected.messages[i].id
            if messageSlots[key] == nil { messageSlots[key] = i }
        }
        for i in state.runs.indices {
            for key in [state.runs[i].inputMessageID, state.runs[i].id]
                where messageSlots[key] != nil && runSlots[key] == nil {
                runSlots[key] = i
            }
        }
    }

    static func runs(_ state: ServerState, id: UUID) -> ArraySlice<Run> {
        guard let i = current?.runSlots[id], state.runs.indices.contains(i)
        else { return state.runs[...] }
        return state.runs[i...i]
    }

    static func originals(in chat: Chat, request: ContextRequest, state: ServerState) -> SavedMessageIndex {
        if let current, current.chat == chat.id, let saved = current.saved,
           saved.matches(request), current.snapshot.workspaceID == state.workspaceID,
           current.snapshot.app.revision == state.app.revision,
           current.snapshot.contextRevision == state.contextRevision,
           current.snapshot.context.requests.sharesRows(with: state.context.requests),
           current.snapshot.context.traces.sharesRows(with: state.context.traces) { return saved }
        return SavedMessageIndex(in: chat, request: request, state: state)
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

/// One immutable read of the current chat. An index only binds a signed
/// address to the live pair. A request still needs its own workspace grant.
struct SavedMessageIndex: Sendable {
    private let request: ContextRequest?
    private var positions = [UUID: Int]()
    private(set) var pairs = [Int: SavedChatTurn]()

    init(in chat: Chat, request: ContextRequest, state: ServerState) {
        self.init(in: chat, device: request.deviceID, state: state, request: request)
    }

    init(in chat: Chat, device: UUID, state: ServerState, request: ContextRequest? = nil, cloud: Bool = true) {
        self.request = request
        if let request {
            guard request.homeResearch == nil, request.scope.chatID == chat.id,
                  request.scope.workspaceID == state.workspaceID,
                  request.scope.path == (try? state.resolve(chat))?.path else { return }
        }
        let before = request.flatMap { pin in chat.messages.firstIndex { $0.id == pin.origin } }
        let cutoff = request.map { min($0.cutoff, $0.historyEnd) } ?? state.app.revision
        let turns = state.savedChatTurns(in: chat, device: device, through: cutoff, before: before,
                                         cloud: request.map { $0.basis?.target.provider.isLocal != true } ?? cloud)
        var duplicates = Set<UUID>()
        for item in turns {
            pairs[item.index] = item
            for id in [item.user.id, item.reply.id] {
                if positions.updateValue(item.index, forKey: id) != nil { duplicates.insert(id) }
            }
        }
        for id in duplicates { positions[id] = nil }
    }

    func matches(_ pin: ContextRequest) -> Bool {
        guard let request else { return false }
        return request.taskID == pin.taskID && request.attemptID == pin.attemptID &&
            request.origin == pin.origin && request.scope == pin.scope && request.deviceID == pin.deviceID &&
            request.cutoff == pin.cutoff && request.historyEnd == pin.historyEnd &&
            request.homeResearch == nil && pin.homeResearch == nil &&
            request.basis?.target.provider == pin.basis?.target.provider
    }

    subscript(id: UUID) -> SavedChatTurn? { positions[id].flatMap { pairs[$0] } }
}
