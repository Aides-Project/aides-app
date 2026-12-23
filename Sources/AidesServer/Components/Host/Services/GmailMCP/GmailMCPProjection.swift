import AidesCore
import Foundation

extension GmailMCPCommand {
    /// Only structuredContent is authoritative. Discard text blocks, resources,
    /// web URLs, MIME, attachments, snippets, recipient lists and hidden metadata.
    func projection(_ value: CJ) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard value.objectValue != nil else { throw invalid }

        func list(_ row: CJ, _ field: String, _ limit: Int) throws -> [CJ] {
            guard let candidate = row[field] else { return [] }
            guard let array = candidate.arrayValue, array.count <= limit else { throw invalid }
            return array
        }
        func identifier(_ row: CJ, _ field: String) throws -> CJ {
            guard let id = row[field]?.stringValue else { throw invalid }
            return try Self.identifier(id)
        }
        func text(_ row: CJ, _ field: String, _ limit: Int) throws -> CJ {
            guard let original = row[field]?.stringValue else { throw invalid }
            return .string(try GmailMCPScreen.text(original, limit: limit, multiline: field == "plaintextBody"))
        }
        func labelIDs(_ row: CJ) throws -> CJ {
            let ids = try list(row, "labelIds", 256).map { item -> CJ in
                guard let label = item.stringValue else { throw invalid }
                return try Self.identifier(label)
            }
            guard Set(ids.compactMap(\.stringValue)).count == ids.count else { throw invalid }
            return .array(ids)
        }
        func message(_ row: CJ, body: Bool, expected: String? = nil) throws -> CJ {
            let id = try identifier(row, "id")
            guard expected == nil || id.stringValue == expected else { throw invalid }
            var fields = ["id":id, "labelIds":try labelIDs(row)]
            for key in ["threadId", "historyId", "messageId"] where row[key] != nil {
                fields[key] = try identifier(row, key)
            }
            for (key, limit) in [("subject",1024), ("sender",512), ("date",64)] where row[key] != nil {
                fields[key] = try text(row, key, limit)
            }
            if body, row["plaintextBody"] != nil { fields["plaintextBody"] = try text(row, "plaintextBody", 512 << 10) }
            return .object(fields)
        }

        switch self {
        case .search(_, let limit):
            var seen = Set<String>()
            let threads = try list(value, "threads", limit).map { thread -> CJ in
                let id = try identifier(thread, "id")
                guard let key = id.stringValue, seen.insert(key).inserted else { throw invalid }
                let rows = try list(thread, "messages", 1).map { row in
                    guard row["threadId"] == nil || row["threadId"] == id else { throw invalid }
                    return try message(row, body: false)
                }
                return .object(["id":id, "messages":.array(rows)])
            }
            var result: [String: CJ] = ["threads":.array(threads)]
            if value["nextPageToken"] != nil { result["nextPageToken"] = try text(value,"nextPageToken",4096) }
            if value["omittedContent"] != nil { result["partial"] = .bool(true) }
            return .object(result)
        case .labels:
            let labels = try list(value, "labels", 1000).map { row -> CJ in
                .object(["labelId":try identifier(row,"labelId"), "name":try text(row,"name",512)])
            }
            return .object(["labels":.array(labels)])
        case .message(let id, let body):
            return try message(value, body: body, expected: id)
        case .trash, .change(_, .restore):
            guard value == .object([:]) else { throw invalid }
            return value
        case .change(let id, _):
            guard value["messageId"] == .string(id) else { throw invalid }
            return .object(["messageId":.string(id), "labelIds":try labelIDs(value)])
        case .submitted(let id, let mail):
            // Compare recipients without exposing any of them as evidence.
            guard try list(value,"toRecipients",100) == mail.to.map(CJ.string),
                  try list(value,"ccRecipients",100) == mail.cc.map(CJ.string),
                  try list(value,"bccRecipients",0).isEmpty else { throw invalid }
            return try message(value,body:false,expected:id)
        case .original(let id):
            guard value["id"] == .string(id), let raw = value["raw"]?.stringValue,
                  raw.utf8.count <= 65536 else { throw invalid }
            return .object(["raw":.string(raw)])
        case .draft(let id):
            guard var fields = try message(value,body:true,expected:id).objectValue,
                  value["htmlBody"] == nil, value["omittedContent"] == nil,
                  try list(value,"bccRecipients",0).isEmpty, try list(value,"attachments",0).isEmpty,
                  try list(value,"attachmentIds",0).isEmpty else { throw invalid }
            // Internal readback only. Never include these in H9 evidence.
            for key in ["toRecipients","ccRecipients"] {
                fields[key] = .array(try list(value,key,100).map {
                    guard let address = $0.stringValue else { throw invalid }
                    return .string(try MailCompose.address(address))
                })
            }
            return .object(fields)
        case .save(let id, _):
            return try message(value, body: false, expected: id)
        case .send, .reply, .forward:
            if case .forward(let id, _) = self, value["originalMessageId"] != .string(id) { throw invalid }
            return try message(value, body: false)
        }
    }
}
