import AidesCore
import Foundation

// Codable synthesis omits these rows from the legacy one-row snapshot.
@propertyWrapper struct PrivateRows: Codable, Sendable {
    var wrappedValue: ContextRows
    init(wrappedValue: ContextRows) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = ContextRows() }
    func encode(to encoder: Encoder) throws {}
}

extension KeyedDecodingContainer {
    func decode(_ type: PrivateRows.Type, forKey key: Key) -> PrivateRows {
        PrivateRows(wrappedValue: ContextRows())
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: PrivateRows, forKey key: Key) {}
}

struct ContextRows: Sendable {
    var requests: [UUID: ContextRequest] = [:]
    var traces: [UUID: ContextTrace] = [:]
    var summaries: [UUID: TurnSummary] = [:]
    var notes: [UUID: ContextNote] = [:]
    var forgotten: [UUID: Bool] = [:]
    var isEmpty: Bool { notes.isEmpty && forgotten.isEmpty && summaries.isEmpty && requests.isEmpty && traces.isEmpty }
}

extension ServerState: WorkspaceRows {
    func workspaceRows() throws -> [String: Data] {
        var result: [String: Data] = [:]
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        func put<T: Encodable>(_ key: String, _ rows: [UUID: T]) throws {
            for (id, value) in rows { result[key + ":" + id.uuidString] = try encoder.encode(value) }
        }
        try put("request", context.requests)
        try put("note", context.notes)
        try put("forgotten", context.forgotten)
        try put("summary", context.summaries)
        try put("trace", context.traces)
        return result
    }

    mutating func restoreRows(_ rows: [String: Data]) throws {
        let decoder = AppJSON.decoder()
        for (key, data) in rows {
            let parts = key.split(separator: ":")
            guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { throw StorageError("Invalid context row") }
            switch parts[0] {
            case "request": context.requests[id] = try decoder.decode(ContextRequest.self, from: data)
            case "note": context.notes[id] = try decoder.decode(ContextNote.self, from: data)
            case "forgotten": context.forgotten[id] = try decoder.decode(Bool.self, from: data)
            case "summary": context.summaries[id] = try decoder.decode(TurnSummary.self, from: data)
            case "trace": context.traces[id] = try decoder.decode(ContextTrace.self, from: data)
            default: throw StorageError("Unsupported context schema")
            }
        }
    }

    func resolve(_ chat: Chat) throws -> ResolvedScope {
        let area = try chatArea(chat.areaID, projectID: chat.projectID)
        if let area { try requireArea(area) }
        guard let workspaceID else { throw StorageError("Missing workspace identity") }
        return ResolvedScope(workspaceID: workspaceID, areaID: area, projectID: chat.projectID,
                             chatID: chat.id, revision: contextRevision ?? 0)
    }

    func validateRequest(_ work: WorkItem, model: ModelProfile) throws {
        // Pre-migration tasks can use the old message only, never newly granted context.
        guard let request = context.requests[work.id] else { return }
        try requirePairedDevice(request.deviceID)
        guard let chat = app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              try resolve(chat) == request.scope, request.taskID == work.id,
              request.origin == replyMessages[work.id], model.id == request.modelID, work.modelID == model.id,
              chat.messages.contains(where: { $0.id == request.origin && $0.role == .user && $0.text == work.instruction }),
              request.connectionID == app.cloudConnection(for: model)?.id,
              request.credentialRevision == app.cloudConnection(for: model)?.credentialRevision,
              request.reviewModelID == app.settings.reviewModelID, request.contextLength == model.contextLength,
              request.preferenceRevision == app.settings.preferenceRevision else {
            throw StorageError("Context or authorization changed. Send a new message.")
        }
    }
}
