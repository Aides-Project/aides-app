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

extension ServerState {
    /// Seed an existing source-linked row from an earlier app. This is
    /// fixture data only, never a call to the current memory write API.
    mutating func loadLegacyLinkedNote(_ saved: ContextNote) throws {
        let source = try #require(saved.source)
        try #require(context.notes[saved.id] == nil && saved.status == .confirmed)
        try #require(app.chats.contains { $0.messages.contains { $0.id == source } })
        var row = saved
        row.eligible = false
        row.version = 1
        row.revision = app.revision
        context.notes[row.id] = row
    }
}
