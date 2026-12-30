import AidesCore
import Foundation

struct ChatRequest: Encodable {
    let id: UUID
    let title: String
    let role = "task"
    let projectID: UUID?
    let areaID: UUID?
    var automaticallyTitle = true

    @MainActor static func opening(_ text: String, in draft: Chat, id: UUID,
                                   selection: TurnSelection?, attached: Bool) -> Self {
        // Creation is committed and synced before message review may even
        // start. Give it no part of the draft, including on an older host.
        let automatic = selection == nil && !attached && ModelContent.classify(text) == .ordinary
        return Self(id: id, title: L10n.text("New Chat"), projectID: draft.projectID,
                    areaID: draft.areaID, automaticallyTitle: automatic)
    }

    func matches(_ chat: Chat) -> Bool {
        chat.role == .task && chat.projectID == projectID && chat.areaID == areaID && chat.archivedAt == nil
    }
}

/// Sync-capable servers support /chats. Older servers and sync-disabled
/// servers share /threads. Scoped creation needs a server that supports Areas.
/// Select the route before every POST: even a failed response may follow a write.
enum ChatRoutes: String {
    case threads, chats

    init(syncAvailable: Bool) { self = syncAvailable ? .chats : .threads }

    enum Action: String {
        case model, messages, archive
        case attachments = "attachment-messages"
        case selected = "selected-messages"
        case messageOnly = "message-only"
        case comparison = "comparison-v2"
        case shared = "shared-checks"
        case agentTools = "agent-tools-v1"
        case agentTerminal = "agent-terminal-v2"
        case browse = "browse-reply"
        case areaChange = "area-change-v1"
        case localReply = "local-reply"
        case followUp = "follow-ups"
        case withdrawFollowUp = "withdraw-follow-up"
    }

    func path(_ action: Action, in id: UUID) -> [String] {
        [action == .browse || action == .areaChange ? Self.chats.rawValue : rawValue, id.uuidString, action.rawValue]
    }

    @MainActor
    func create(_ request: ChatRequest, known: Set<UUID>,
                post: ([String]) async throws -> [Chat]) async throws -> UUID {
        let legacyHome = self == .threads && request.projectID == nil && request.areaID == nil
        let route: Self = legacyHome ? .threads : .chats
        let chats = try await post([route.rawValue])
        if let created = chats.first(where: { $0.id == request.id }) {
            if request.matches(created) { return created.id }
        } else if legacyHome {
            // A pre-Area server assigns its own ID. Never guess between concurrent creations.
            let matches = chats.filter {
                !known.contains($0.id) && $0.title == request.title && request.matches($0)
            }
            if matches.count == 1, let match = matches.first { return match.id }
        }
        throw ServerError.response(status: 409, message: "Could not identify the new chat. Open it from the chat list to continue.")
    }
}
