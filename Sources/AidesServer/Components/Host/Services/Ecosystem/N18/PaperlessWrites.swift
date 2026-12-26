import AidesCore
import Foundation

extension PaperlessAPI {
    /// Edits always retain the selected category. Only the changed properties
    /// are sent, never ownership, permissions, extracted text or file bytes.
    func edit(commit: Bool) async throws -> CJ {
        let raw = try await selected()
        guard raw["user_can_change"] == .bool(true) else { throw ComponentAdapterError.denied }
        let before = try document(raw)
        let id = try Self.id(raw["id"])
        let title = try value("newTitle",limit:128)
        let oldTitle = raw["title"]?.text ?? ""
        let oldTags = try tags(raw)
        let proposed = try value("newTags",limit:512)
        var tags = oldTags, patch = [String:CJ]()
        if !title.isEmpty && title != oldTitle { patch["title"] = .string(title) }
        if !proposed.isEmpty {
            tags = try proposed.components(separatedBy:",").map { try Self.decimal($0.trimmingCharacters(in:.whitespaces)) }.sorted()
            guard Set(tags).count == tags.count, tags.contains(tag), tags.count <= 128 else { throw ComponentAdapterError.denied }
            if tags != oldTags { patch["tags"] = .array(tags.map(CJ.int)) }
        }
        guard !patch.isEmpty else { throw ComponentAdapterError.invalid }
        let nextTitle = patch["title"] ?? .string(oldTitle)
        let nextTags = CJ.string(tags.map(String.init).joined(separator:","))
        let proof = try seal("edit",[before.field("version"),TaskBasis.fingerprint(patch)])
        let diff: CJ = .object(["id":.int(id),"oldTitle":.string(oldTitle),"newTitle":nextTitle,
                                "oldTags":before["tags"] ?? .string(""),"newTags":nextTags])
        if !commit { return .object(["review":.string(proof),"items":.array([diff])]) }
        guard input["review"] == .string(proof) else { throw ComponentAdapterError.conflict }
        // Paperless does not promise atomic conditional PATCH. Minimise the
        // window with a fresh permission/version check and verify afterwards.
        let saved = try await json(Self.docs + [String(id)], command:.patch(.object(patch)))
        guard saved["id"] == .int(id) else { throw ComponentAdapterError.unknown }
        let verified = try document(await read(id))
        guard verified["title"] == nextTitle, verified["tags"] == nextTags else { throw ComponentAdapterError.unknown }
        return .object(["items":.array([diff])])
    }

    func submit(name: String, mime: String, bytes: Data) async throws -> CJ {
        let destination = try await json(["api","tags",String(tag)],["fields":"id"])
        guard destination["id"] == .int(tag) else { throw ComponentAdapterError.denied }
        let queued = try await json(Self.docs + ["post_document"],
                                    command:.paperlessUpload(name:name,mime:mime,data:bytes,tag:tag))
        guard let id = queued.uuid?.uuidString.lowercased() else { throw ComponentAdapterError.unknown }
        return job(id, reference:try id + "." + seal("upload",[id]), status:"processing")
    }

    func job(_ id: String, reference: String, status: String, document: CJ? = nil) -> CJ {
        var fields: [String:CJ] = ["taskID":.string(id), "reference":.string(reference),"status":.string(status)]
        fields["id"] = document?["id"]
        fields["title"] = document?["title"]
        fields["original"] = document?["original"]
        return .object(fields)
    }

    func task() async throws -> CJ {
        let ref = try value("reference",limit:90)
        let parts = ref.components(separatedBy:".")
        guard parts.count == 2, let id = UUID(uuidString:parts[0])?.uuidString.lowercased(),
              try seal("upload",[id]) == parts[1] else { throw ComponentAdapterError.denied }
        let data = try await json(["api","tasks"],["task_id":id])
        guard let tasks = data.arrayValue, tasks.count <= 1 else { throw ComponentAdapterError.invalid }
        guard let task = tasks.first else { return job(id,reference:ref,status:"unconfirmed") }
        guard task["task_id"]?.uuid == UUID(uuidString:id) else { throw ComponentAdapterError.denied }
        if task["duplicate_documents"]?.list.isEmpty == false {
            return job(id,reference:ref,status:"duplicate")
        }
        switch task["status"]?.text {
        case "PENDING","RECEIVED","STARTED","RETRY": return job(id,reference:ref,status:"processing")
        case "FAILURE","REVOKED": return job(id,reference:ref,status:"failed")
        case "SUCCESS":
            guard let value = task["related_document"], value != .null else { return job(id,reference:ref,status:"unconfirmed") }
            let key = try value.stringValue.map(Self.decimal) ?? Self.id(value)
            let doc = try document(await read(key))
            return job(id,reference:ref,status:"verified",document:doc)
        default: return job(id,reference:ref,status:"unconfirmed")
        }
    }
}
