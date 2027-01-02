import AidesCore
import Foundation
import Vapor

/// An independent read. No source RPCs, mutation, preview, tool or model calls.
func registerContextDocumentRoute(_ api: RoutesBuilder, service: AidesService) {
    api.get("threads", ":id", "context-document") { request in
        let device = try await service.authenticatedDevice(request)
        let chat = try id(request)
        let query = try ContextDocumentQuery(request.url.query)
        // Keep authorization, reconstruction and projection on a single live
        // snapshot. The enclosing middleware checks the session again on exit.
        return try await service.store.inspect { state, _ in
            try json(state.contextPage(chatID: chat, device: device, query: query))
        }
    }
}

struct ContextDocumentQuery: Sendable {
    let task: UUID
    let call: UUID?
    let revision: UUID?
    let originals: Int?
    let page: Int

    init(_ raw: String?) throws {
        // These fields are unreserved ASCII only. Never drop a malformed
        // optional value and inadvertently open the newest record instead.
        let bad = Abort(.badRequest)
        guard let raw, raw.utf8.count <= 256 else { throw bad }
        var fields: [Substring: Substring] = [:]
        for pair in raw.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty, fields[parts[0]] == nil,
                  ["task", "call", "revision", "page", "originals"].contains(parts[0]) else { throw bad }
            fields[parts[0]] = parts[1]
        }
        func uuid(_ value: Substring) throws -> UUID {
            guard let id = UUID(uuidString: String(value)) else { throw bad }
            return id
        }
        func number(_ value: Substring) throws -> Int {
            guard let n = Int(value), n >= 0, String(n) == value else { throw bad }
            return n
        }
        guard let task = try fields["task"].map(uuid) else { throw bad }
        self.task = task
        call = try fields["call"].map(uuid)
        revision = try fields["revision"].map(uuid)
        page = try fields["page"].map(number) ?? 0
        originals = try fields["originals"].map(number)
        guard revision == nil || call != nil,
              (fields["page"] == nil && originals == nil) || revision != nil else { throw bad }
    }
}

extension ServerState {
    func contextPage(chatID: UUID, device: UUID, query: ContextDocumentQuery) throws -> ChatContextDocument {
        try requirePairedDevice(device)
        guard let chat = app.chats.first(where: { $0.id == chatID }),
              let pin = context.requests[query.task], pin.scope.chatID == chatID,
              pin.documentSequence != nil else { throw Abort(.notFound) }
        guard let workspaceID, workspaceID == pin.scope.workspaceID, chat.archivedAt == nil,
              chat.modelID == pin.modelID else { throw Abort(.forbidden) }

        let order: [UUID]
        do { order = try contextDocumentCalls(for: query.task, device: device) }
        catch { throw Abort(.forbidden) }
        guard let call = query.call ?? order.last, let index = order.firstIndex(of: call),
              let record = context.calls[call], record.taskID == query.task, record.modelID == pin.modelID,
              record.attemptID == pin.attemptID, let sent = record.dispatchedAt else { throw Abort(.notFound) }

        let view: ContextDocumentView
        do { view = try contextDocument(for: query.task, device: device, call: call) }
        catch { throw Abort(.forbidden) }
        guard view.taskID == query.task, view.callID == call,
              query.revision == nil || query.revision == view.revision else { throw Abort(.conflict) }

        let page = try ContextDocumentPages(view.sections, chat: chat, page: query.page,
                                            originals: query.originals)
        // Never round up or allow a source that expired during reconstruction.
        let lifetime = try view.expiresAt.map { expiry in
            guard let millis = Int(exactly: (expiry.timeIntervalSinceNow * 1000).rounded(.down)),
                  millis > 0 else { throw Abort(.conflict) }
            return millis
        }
        return ChatContextDocument(workspaceID: workspaceID, chatID: chatID, taskID: query.task,
            originID: pin.origin, modelID: record.modelID, callID: call, revision: view.revision,
            sentAt: sent, ordinal: index + 1, earlier: index == 0 ? nil : order[index - 1],
            later: index + 1 < order.count ? order[index + 1] : nil, originals: query.originals,
            page: query.page, pageCount: page.count, sections: page.items, validForMilliseconds: lifetime)
    }
}

/// Bound each response, not the number of pages. A long paragraph is split
/// at Character boundaries. A single unusually long grapheme may span pages,
/// but a Unicode scalar is never split or reconstructed with a replacement.
struct ContextDocumentPages {
    typealias Row = ChatContextDocument.Section
    private static let bytes = 16 * 1024
    private static let rows = 48
    private(set) var count = 1
    private(set) var items: [Row] = []
    private var used = 0
    private var rows = 0
    private let wanted: Int

    init(_ sections: [ContextDocumentView.Section], chat: Chat, page: Int, originals: Int?) throws {
        wanted = page
        // Use the chat solely to verify location links. Never expand an
        // excerpt to a full message or serialize a Message or SourceLocation.
        var messages: [UUID: Message] = [:]
        var duplicates = Set<UUID>()
        for message in chat.messages {
            if messages.updateValue(message, forKey: message.id) != nil { duplicates.insert(message.id) }
        }
        func target(_ id: UUID, text: String) -> Message? {
            guard !duplicates.contains(id), let m = messages[id], m.role != .system, m.handoff == nil,
                  m.privateReplyExpiry == nil, m.notificationKind == nil,
                  m.text.utf8.elementsEqual(text.utf8) else { return nil }
            return m
        }
        if let originals {
            guard sections.indices.contains(originals) else { throw Abort(.conflict) }
            let section = sections[originals]
            guard section.summarized, section.text != nil, !section.originals.isEmpty else { throw Abort(.conflict) }
            for (index, original) in section.originals.enumerated() {
                guard let m = target(original.id, text: original.text), original.role == m.role,
                      HistoryClassification.level(m.text) == .ordinary else { throw Abort(.conflict) }
                append(.init(id: index, kind: .history, state: .original, role: m.role,
                             messageID: m.id, date: m.createdAt, text: m.text))
            }
        } else {
            for (index, section) in sections.enumerated() {
                guard let text = section.text else {
                    append(.init(id: index, kind: section.kind, state: .unavailable,
                                 detail: section.detail, sentWhenUnavailable: section.loaded ? true : nil))
                    continue
                }
                let location = section.sources.count == 1 && !section.summarized ? section.sources.first : nil
                let message = location.flatMap { target($0.id, text: text) }
                append(.init(id: index, kind: section.kind, state: section.loaded ? .retained : .available,
                             role: message?.role ?? section.role, messageID: message?.id, date: message?.createdAt,
                             text: text, summarized: section.summarized,
                             hasOriginals: section.summarized && !section.originals.isEmpty, detail: section.detail))
            }
        }
        guard (0..<count).contains(page) else { throw Abort(.conflict) }
    }

    private mutating func append(_ row: Row) {
        let text = row.text ?? ""
        var start = text.startIndex
        repeat {
            if rows >= Self.rows || (rows > 0 && used + text.utf8.count > Self.bytes) {
                count += 1
                rows = 0
                used = 0
            }
            let remaining = text.utf8[start...]
            let end: String.Index
            if remaining.count <= Self.bytes {
                end = text.endIndex
            } else {
                var cut = remaining.index(start, offsetBy: Self.bytes)
                while cut.samePosition(in: text.unicodeScalars) == nil {
                    cut = remaining.index(before: cut)
                }
                // Never give String.index(before:) a partial UTF-8 scalar.
                // Prefer a whole grapheme. Limit backtracking on a pathological
                // combining sequence and preserve every scalar in that case.
                var boundary = cut
                for _ in 0..<64 {
                    if String.Index(boundary, within: text) != nil { break }
                    boundary = text.unicodeScalars.index(before: boundary)
                }
                end = String.Index(boundary, within: text) ?? cut
            }
            if count - 1 == wanted {
                let part = row.text == nil ? nil : String(text.unicodeScalars[start..<end])
                items.append(.init(id: row.id, kind: row.kind, state: row.state, role: row.role,
                                   messageID: row.messageID, date: row.date, text: part,
                                   summarized: row.summarized, hasOriginals: row.hasOriginals,
                                   continued: start != text.startIndex, detail: row.detail,
                                   sentWhenUnavailable: row.sentWhenUnavailable))
            }
            rows += 1
            used += remaining.distance(from: start, to: end)
            start = end
        } while start < text.endIndex
    }
}
