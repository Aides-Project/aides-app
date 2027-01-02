import AidesCore
import Foundation
import Vapor

/// Read a fresh, authorized snapshot for every slice. A revision is only
/// a consistency check, never a selector for a previous document.
func registerContextDocumentRoute(_ api: RoutesBuilder, service: AidesService) {
    api.get("threads", ":id", "current-context") { request in
        let session = try await service.authenticatedSession(request)
        let chat = try id(request)
        let query = try CurrentContextQuery(request.url.query)
        return try await service.store.inspect { state, _ in
            try session.validate(in: state)
            return try json(state.currentContextPage(chatID: chat, device: session.device, query: query))
        }
    }
}

struct CurrentContextQuery: Sendable {
    let model: UUID?
    let revision: UUID?
    let page: Int

    init(_ raw: String?) throws {
        let bad = Abort(.badRequest)
        guard let raw, raw.utf8.count <= 128 else { throw bad }
        var fields = [Substring: Substring]()
        for pair in raw.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty, fields[parts[0]] == nil,
                  ["model", "revision", "page"].contains(parts[0]) else { throw bad }
            fields[parts[0]] = parts[1]
        }
        func uuid(_ value: Substring?) throws -> UUID {
            guard let value, value.utf8.count == 36, let id = UUID(uuidString: String(value)),
                  value.uppercased() == id.uuidString else { throw bad }
            return id
        }
        model = fields["model"] == "none" ? nil : try uuid(fields["model"])
        if fields.count == 1 {
            revision = nil
            page = 0
        } else {
            revision = try uuid(fields["revision"])
            guard let raw = fields["page"], let index = Int(raw), index >= 0, String(index) == raw else { throw bad }
            page = index
        }
    }
}

extension ServerState {
    func currentContextPage(chatID: UUID, device: UUID, query: CurrentContextQuery) throws -> ChatCurrentContext {
        try requirePairedDevice(device)
        guard let workspaceID, let chat = app.chats.first(where: { $0.id == chatID }) else { throw Abort(.notFound) }
        guard chat.archivedAt == nil else { throw Abort(.forbidden) }
        guard chat.modelID == query.model else { throw Abort(.conflict) }
        let document: CurrentChatDocument
        do { document = try currentChatDocument(chatID: chatID, device: device) }
        catch is CancellationError { throw CancellationError() }
        catch { throw Abort(.forbidden) }
        guard query.revision == nil || document.revision == query.revision else { throw Abort(.conflict) }
        let page = try CurrentContextPage(document.entries, at: query.page)
        return ChatCurrentContext(workspaceID: workspaceID, chatID: chatID, modelID: query.model,
                                  revision: document.revision, page: query.page,
                                  pageCount: page.count, sections: page.sections)
    }
}

/// Bound the transport cost of one response only. Splitting at a Unicode
/// scalar boundary is lossless because the UI joins before displaying.
struct CurrentContextPage {
    // Every GET revalidates the whole document. Keep ordinary chats in
    // one trip while bounding even six-byte JSON escapes to under 2 MiB
    // with the per-section overhead included.
    static let bytes = 256 * 1024
    static let rows = 1_024
    private(set) var count = 1
    private(set) var sections = [ChatCurrentContext.Section]()

    init(_ entries: [CurrentChatDocument.Entry], at page: Int) throws {
        var used = 0
        var rows = 0
        for entry in entries {
            guard entry.role != .system else { throw Abort(.forbidden) }
            let bytes = entry.text.utf8
            var start = bytes.startIndex
            var remaining = bytes.count
            repeat {
                try Task.checkCancellation()
                if rows == Self.rows || (rows > 0 && remaining > Self.bytes - used) {
                    count += 1
                    rows = 0
                    used = 0
                }
                var end = bytes.index(start, offsetBy: min(remaining, Self.bytes - used))
                while end != bytes.endIndex && bytes[end] & 0xC0 == 0x80 {
                    end = bytes.index(before: end)
                }
                if page == count - 1 {
                    let continued = start != bytes.startIndex
                    let text = !continued && end == bytes.endIndex
                        ? entry.text : String(entry.text.unicodeScalars[start..<end])
                    sections.append(.init(role: entry.role, text: text, continued: continued))
                }
                let size = bytes.distance(from: start, to: end)
                used += size
                remaining -= size
                rows += 1
                start = end
            } while remaining > 0
        }
        guard (0..<count).contains(page) else { throw Abort(.conflict) }
    }
}
