import AidesCore
import Foundation

/// Only visible text is projected. Never render provider HTML, fetch media,
/// resolve a mention or traverse the private payload of a macro.
struct ConfluenceDocument: Sendable {
    let raw: CJ
    let lines: [String]
    let editable: Bool
    var plain: String { lines.joined(separator:"\n") }

    init(_ string: String) throws {
        guard string.utf8.count <= 512 << 10,
              let doc = try? ComponentJSONDocument.decode(Data(string.utf8),path:"confluence.adf",maxDepth:32),
              doc["type"] == .string("doc"), doc["version"] == .int(1),
              let blocks = doc["content"]?.arrayValue, blocks.count <= 512 else { throw ComponentAdapterError.invalid }
        var simple = true
        func visit(_ node: CJ) -> String {
            switch node["type"]?.stringValue {
            case "text":
                let text = node["text"]?.stringValue ?? ""
                guard ConfluenceScope.safe(text,bytes:32768,multiline:true) || text.allSatisfy({ $0 == " " })
                else { simple = false; return "[…]" }
                return text
            case "paragraph": return node["content"]?.list.map(visit).joined() ?? ""
            case "heading","codeBlock","blockquote","panel","expand","nestedExpand","table","tableRow","tableCell",
                 "tableHeader","orderedList","bulletList","listItem","taskList","taskItem","decisionList","decisionItem":
                simple = false
                return node["content"]?.list.map(visit).joined(separator:" ") ?? ""
            case "hardBreak": simple = false; return "\n"
            default: simple = false; return "[…]"
            }
        }
        let lines = blocks.map(visit)
        guard lines.joined(separator:"\n").utf8.count <= 32768 else { throw ComponentAdapterError.limit }
        self.lines = lines
        self.raw = doc
        editable = simple && blocks.allSatisfy { block in
            block["type"] == .string("paragraph") && block["marks"] == nil &&
                (block["content"]?.arrayValue ?? []).allSatisfy { node in
                    node["type"] == .string("text") && node["marks"] == nil && node["text"]?.stringValue != nil
                }
        }
    }

    static func body(_ text: String, appendTo base: Self? = nil) throws -> CJ {
        guard base?.editable != false else { throw ComponentAdapterError.conflict }
        var doc: [String:CJ] = base?.raw.objectValue ?? ["type":.string("doc"),"version":.int(1)]
        let blocks: [CJ] = text.components(separatedBy:"\n").map { line in
            let children: [CJ] = line.isEmpty ? [] : [.object(["type":.string("text"),"text":.string(line)])]
            return .object(["type":.string("paragraph"),"content":.array(children)])
        }
        doc["content"] = .array((doc["content"]?.list ?? []) + blocks)
        guard let value = String(data:try JSONEncoder().encode(CJ.object(doc)),encoding:.utf8),
              try Self(value).editable else { throw ComponentAdapterError.invalid }
        return .object(["representation":.string("atlas_doc_format"),"value":.string(value)])
    }

    func changes(from previous: Self) -> String {
        lines.difference(from:previous.lines).map { change in
            switch change {
            case .insert(let i,let line,_): "+ ¶\(i + 1) \(line)"
            case .remove(let i,let line,_): "− ¶\(i + 1) \(line)"
            }
        }.joined(separator:"\n")
    }
}

struct ConfluencePage: Sendable {
    let id, parent, state, title, updated, author: String
    let version: Int
    let body: ConfluenceDocument?

    init(_ value: CJ, scope: ConfluenceScope, id: String, state: String, content: Bool) throws {
        guard value["id"] == .string(id), value["spaceId"] == .string(scope.space),
              value["status"] == .string(state), let title = value["title"]?.stringValue,
              ConfluenceScope.safe(title,bytes:1024), let revision = value["version"],
              let version = revision["number"]?.intValue, (1...2_147_483_647).contains(version),
              let date = revision["createdAt"]?.stringValue, date.utf8.count <= 64,
              (try? Date.ISO8601FormatStyle(includingFractionalSeconds:true).parse(date)) != nil ||
                (try? Date.ISO8601FormatStyle().parse(date)) != nil else { throw ComponentAdapterError.denied }
        if value["parentId"] == nil || value["parentId"] == .null {
            guard id == scope.root else { throw ComponentAdapterError.denied }
            parent = ""
        } else {
            parent = try ConfluenceScope.identifier(value["parentId"]?.stringValue)
            guard parent != id else { throw ComponentAdapterError.denied }
        }
        author = value["authorId"]?.stringValue ?? ""
        self.id = id
        self.version = version
        self.title = title
        self.state = state
        self.updated = date
        if content {
            guard let adf = value["body"]?["atlas_doc_format"]?["value"]?.stringValue
            else { throw ComponentAdapterError.invalid }
            body = try ConfluenceDocument(adf)
        } else { body = nil }
    }
}
