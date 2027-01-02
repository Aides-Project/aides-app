import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ServerState {
    /// Simulate an unavailable original in a disposable transcript. There is
    /// no user setting involved. Preserve all other texts and identifiers.
    mutating func removeFixtureExchange(containing id: UUID) throws {
        let slot = try #require(app.chats.firstIndex { $0.messages.contains { $0.id == id } })
        let rows = app.chats[slot].messages
        let position = try #require(rows.firstIndex { $0.id == id })
        let first = rows[position].role == .assistant ? position - 1 : position
        try #require(first >= 0 && rows[first].role == .user)
        let end = first + 1 < rows.count && rows[first + 1].role == .assistant ? first + 2 : first + 1
        app.chats[slot].messages.removeSubrange(first..<end)
        revise()
    }
}
