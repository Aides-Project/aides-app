import AidesCore
import Foundation

extension FastmailReader {
    func extract() async throws -> CJ {
        guard session.request.caller == "agent" else { throw ComponentAdapterError.denied }
        _ = try await selected()
        let fields = Self.revision + ["bodyStructure","textBody","htmlBody","bodyValues"]
        let (item, _) = try await selected(fields, bytes: 256 << 10)
        let (body, type) = try Self.body(item)
        let plain = try ContentHost.plainText(body:body,mediaType:type)
        let excerpt = String(decoding:plain.utf8.prefix(4096),as:UTF8.self)
        return .object(["status":.string(plain == excerpt ? "ok" : "partial"),
                        "text":.string(try ContentUse.screen(excerpt)), "id":try .string(input.field("id")),
                        "version":try .string(input.field("version"))])
    }

    func open() async throws -> CJ {
        // Reject stale references before requesting any body bytes, and
        // check again on the response to cover a concurrent modification.
        _ = try await selected()
        let fields = Self.revision + ["subject","bodyStructure","textBody","htmlBody","bodyValues"]
        let (item, _) = try await selected(fields, bytes: 256 << 10)
        let (body, type) = try Self.body(item)
        let preview = try await ContentHost.preview(session.request, source: "Fastmail",
                                                    body: body, mediaType: type)
        return .object(["status":.string("ok"), "contentPreview":preview,
                        "title":.string(Self.display(item["subject"]?.stringValue, limit: 2048))])
    }

    // Only render inline parts that occur both in the MIME tree and in the
    // server's body selection. No attachment load, remote image, or CID fetch.
    static func body(_ item: CJ) throws -> (Data, String) {
        guard let root = item["bodyStructure"], let values = item["bodyValues"]?.objectValue else {
            throw ComponentAdapterError.invalid
        }
        var budget = ContentPartBudget(), inline = [String:String](), ids = Set<String>()
        func visit(_ part: CJ, depth: Int, attached: Bool) throws {
            let id = part["partId"]?.stringValue
            let blocked = attached || part["disposition"]?.text.lowercased() == "attachment"
            let text = id.flatMap { values[$0]?["value"]?.stringValue }
            try budget.consume(depth: depth, bytes: text?.utf8.count ?? 0)
            if let id {
                guard ids.insert(id).inserted else { throw ComponentAdapterError.invalid }
                if !blocked { inline[id] = try part.field("type").lowercased() }
            }
            for child in part["subParts"]?.list ?? [] { try visit(child, depth: depth + 1, attached: blocked) }
        }
        try visit(root, depth: 0, attached: false)
        guard Set(values.keys).isSubset(of: inline.keys) else { throw ComponentAdapterError.denied }
        for (field, type) in [("textBody", "text/plain"), ("htmlBody", "text/html")] {
            var body = Data(), seen = Set<String>()
            for part in item[field]?.list ?? [] where part["type"]?.text.lowercased() == type {
                let id = try part.field("partId")
                guard inline[id] == type, seen.insert(id).inserted, let value = values[id],
                      let text = value["value"]?.stringValue, value["isEncodingProblem"] == .bool(false),
                      value["isTruncated"] == .bool(false) else { throw ComponentAdapterError.invalid }
                if !body.isEmpty { body.append(10) }
                guard body.count + text.utf8.count <= 256 << 10 else { throw ComponentAdapterError.limit }
                body.append(contentsOf: text.utf8)
            }
            if !body.isEmpty { return (body, type) }
        }
        throw ComponentAdapterError.unavailable
    }
}
