import AidesCore
import Foundation

/// Tickets only keep a digest. File contents, Google revision strings and text
/// from the diff are never stored here, and tickets cannot be replayed.
actor DocsReviews {
    static let shared = DocsReviews()
    private var issued: [String:(String, Date)] = [:]

    func issue(_ digest: String, now: Date = .now) throws -> String {
        issued = issued.filter { $0.value.1 > now }
        guard issued.count < 512 else { throw ComponentAdapterError.limit }
        let id = UUID().uuidString
        issued[id] = (digest, now.addingTimeInterval(300))
        return id
    }

    func consume(_ ticket: String, digest: String, now: Date = .now) throws {
        guard let entry = issued.removeValue(forKey:ticket), entry.0 == digest, entry.1 > now
        else { throw ComponentAdapterError.conflict }
    }
}

struct DocsWorkflow: Sendable {
    enum Call: Sendable, Equatable {
        case get(String), create(String), update(String,CJ)
        case mcp(String,[String:CJ])
    }

    let agent: Bool
    let scope: String
    let send: @Sendable (Call) async throws -> CJ

    static func valid(_ id: String) -> Bool {
        id != "root" && id.wholeMatch(of: /[A-Za-z0-9_-]{1,200}/) != nil
    }

    private func get(_ id: String) async throws -> DocsSnapshot {
        guard Self.valid(id) else { throw ComponentAdapterError.denied }
        if agent {
            let reply = try await send(.mcp("read_doc",["documentId":.string(id),"commentsIncluded":.bool(false)]))
            // The MCP response content is a Struct. A prose-only reply or an
            // unversioned excerpt must never be treated as an editable file.
            guard let content = reply["content"] else { throw ComponentAdapterError.unavailable }
            return try DocsSnapshot(content,id:id)
        }
        return try DocsSnapshot(await send(.get(id)),id:id)
    }

    func create(_ input: CJ) async throws -> CJ {
        guard !agent, let title = input["title"]?.stringValue,
              !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, title.utf8.count <= 256,
              title.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        let result = try await send(.create(title))
        guard let id = result["documentId"]?.stringValue, Self.valid(id),
              result["title"] == .string(title) else { throw ComponentAdapterError.unknown }
        let fresh = try await get(id)
        guard fresh.title == title, fresh.revision != nil else { throw ComponentAdapterError.unknown }
        return .object(["id":.string(id),"title":.string(title)])
    }

    func run(_ operation: String, id: String, input: CJ) async throws -> CJ {
        let doc = try await get(id)
        if operation == "read" { return try doc.read(input) }
        guard ["preview","commit"].contains(operation) else { throw ComponentAdapterError.denied }
        let patch = try doc.patch(input)
        var values = input.objectValue ?? [:]
        let ticket = values.removeValue(forKey:"review")?.stringValue
        let fingerprint = try TaskBasis.fingerprint(CJ.array([.string(scope),.string(id),.string(doc.title),
            .object(values),.string(patch.before),.string(patch.after),patch.body]))
        var result: [String:CJ] = ["id":.string(id),"title":.string(doc.title),"tab":.string(patch.target.tab),
            "paragraph":.int(patch.target.ordinal),"mode":.string(patch.mode)]
        if operation == "preview" {
            result["before"] = .string(patch.before)
            result["after"] = .string(patch.after)
            result["review"] = .string(try await DocsReviews.shared.issue(fingerprint))
            return .object(result)
        }
        guard let ticket else { throw ComponentAdapterError.denied }
        try await DocsReviews.shared.consume(ticket,digest:fingerprint)
        let receipt: CJ
        if agent {
            var args = patch.body.objectValue ?? [:]
            args["documentId"] = .string(id)
            receipt = try await send(.mcp("update_doc",args))
        } else {
            receipt = try await send(.update(id,patch.body))
            guard receipt["documentId"] == .string(id) else { throw ComponentAdapterError.unknown }
        }
        let fresh = try await get(id)
        try patch.verify(fresh,receipt:receipt)
        result["verified"] = .bool(true)
        return .object(result)
    }
}
