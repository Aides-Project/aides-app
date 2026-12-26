import AidesCore
import Foundation

extension ReadwiseV2 {
    static func required(_ input: CJ, _ key: String, limit: Int) throws -> String {
        let value = try input.field(key)
        guard value.utf16.count <= limit, !value.contains("\0") else { throw ComponentAdapterError.invalid }
        return value
    }

    func create(_ input: CJ) async throws -> CJ {
        let title = try Self.required(input, "title", limit: 511)
        let text = try Self.required(input, "text", limit: 8191)
        let book: CJ = .object(["title": .string(title), "text": .string(text), "source_type": .string("aides")])
        let reply = try await exchange(.post(.object(["highlights": .array([book])])), ["highlights"], [])
        try Self.check(reply)
        guard reply.status == 200 else { throw ComponentAdapterError.unknown }
        // CREATE is the only v2 response whose root is an array.
        let wrapped = Data(#"{"books":"#.utf8) + reply.body + Data("}".utf8)
        let saved = try ComponentJSONDocument.decode(wrapped, path: "readwise-create", unsignedNumberKeys: ["id"])
        // Readwise deduplicates a repeated title/author/text/source URL. No
        // modified ID is insufficient evidence to claim a new highlight.
        guard saved.objectValue?.count == 1, let list = saved["books"]?.arrayValue, list.count == 1, let first = list.first,
              first["title"] == .string(title), let modified = first["modified_highlights"]?.arrayValue,
              modified.count == 1 else { throw ComponentAdapterError.unknown }
        let id = try Self.number(modified.first)
        let actual = try await detail(id)
        guard actual["text"] == .string(text), try Self.number(actual["book_id"]) == Self.number(first["id"])
        else { throw ComponentAdapterError.unknown }
        return Self.result([try Self.project(actual)], status: "verified")
    }

    func edit(_ input: CJ) async throws -> CJ {
        let id = try Self.number(input.field("id"))
        let note = try Self.required(input, "note", limit: 8191)
        let current = try await detail(id)
        let expected = try Self.project(current)
        guard expected["editable"] == .bool(true), expected["version"] == input["version"],
              expected["book"] == input["book"], expected["note"] == input["old"],
              expected["text"] == input["text"], expected["note"] != .string(note)
        else { throw ComponentAdapterError.conflict }
        let reply = try await exchange(.patch(.object(["note": .string(note)])), ["highlights", id], [])
        guard try Self.number(Self.decode(reply)["id"]) == id else { throw ComponentAdapterError.unknown }
        let actual = try await detail(id)
        guard actual["note"] == .string(note), actual["text"] == current["text"],
              actual["book_id"] == current["book_id"] else { throw ComponentAdapterError.unknown }
        return Self.result([try Self.project(actual)], status: "verified")
    }
}

/// Prevent two local approvals from racing between the same preflight and
/// read-back. Other devices outside Aides may still change the remote note.
actor ReadwiseWriteGate {
    static let shared = ReadwiseWriteGate()
    private var active = Set<UUID>()

    func perform(_ generation: UUID, apply: @Sendable () async throws -> CJ) async throws -> CJ {
        guard active.insert(generation).inserted else { throw ComponentAdapterError.conflict }
        defer { active.remove(generation) }
        try Task.checkCancellation()
        return try await apply()
    }
}
