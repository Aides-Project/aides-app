import AidesCore
import Foundation

struct LarkDocument: Sendable {
    let file: LarkFile
    let title: String
    let revision: Int
    let version: String
    var path: [String] { ["docx","v1","documents",file.id,"blocks"] }
    var query: [URLQueryItem] { [.init(name:"document_revision_id",value:String(revision))] }
    var metadata: [String:CJ] {
        ["document":.string(title),"revision":.string(String(revision)),"version":.string(version)]
    }

    init(_ value: CJ, file: LarkFile, api: LarkAPI) throws {
        guard let data = value["document"], data["document_id"] == .string(file.id),
              let title = data["title"]?.stringValue, title.utf8.count <= 1024,
              let revision = data["revision_id"]?.intValue, (1...9_007_199_254_740_991).contains(revision)
        else { throw ComponentAdapterError.invalid }
        self.file = file
        self.title = title
        self.revision = revision
        version = try TaskBasis.fingerprint([api.binding,api.resource,api.openID,file.id,file.link,
                                             title,String(revision)])
    }

    /// Project only plain text. Never resolve a mention, embedded document,
    /// image or rich-text URL, even when its title looks like a local file.
    func project(_ row: CJ, expected: String? = nil) throws -> CJ {
        guard let id = row["block_id"]?.stringValue, LarkAPI.valid(id),
              expected == nil || expected == id, let type = row["block_type"]?.intValue, type > 0
        else { throw ComponentAdapterError.invalid }
        let key: String?
        switch type {
        case 1: key = "page"
        case 2: key = "text"
        case 3...11: key = "heading" + String(type - 2)
        case 12: key = "bullet"
        case 13: key = "ordered"
        case 14: key = "code"
        case 15: key = "quote"
        case 17: key = "todo"
        default: key = nil
        }
        var text = ""
        if let key {
            guard let body = row[key], body.objectValue != nil,
                  body["elements"] == nil || body["elements"]?.arrayValue != nil else {
                throw ComponentAdapterError.invalid
            }
            for run in body["elements"]?.arrayValue ?? [] {
                if let raw = run["text_run"] {
                    guard let content = raw["content"]?.stringValue else { throw ComponentAdapterError.invalid }
                    text.append(content)
                } else {
                    text.append("…")
                }
                guard text.utf8.count <= 16384 else { throw ComponentAdapterError.limit }
            }
        }
        let kind = type == 2 ? "paragraph" : ((1...11).contains(type) ? "heading" : "other")
        return .object(["id":.string(id),"type":.string(kind),"title":.string(text.isEmpty ? "…" : text),
                        "link":.string(file.link + "#" + id)])
    }
}

extension LarkAPI {
    func document(_ file: LarkFile) async throws -> LarkDocument {
        let info = try await request(.get,["docx","v1","documents",file.id])
        return try LarkDocument(info,file:file,api:self)
    }

    private func single(_ id: String, _ doc: LarkDocument) async throws -> CJ {
        guard Self.valid(id) else { throw ComponentAdapterError.invalid }
        let data = try await request(.get,doc.path + [id],doc.query)
        guard let block = data["block"], block["block_id"] == .string(id) else {
            throw ComponentAdapterError.invalid
        }
        return block
    }

    func blocks(_ file: LarkFile) async throws -> CJ {
        let target = try page()
        let doc = try await document(file)
        var rows = [CJ](), ids = Set<String>(), next: Int?
        if let id = input["block"]?.stringValue, !id.isEmpty {
            guard target == 1 else { throw ComponentAdapterError.invalid }
            rows = [try doc.project(await single(id,doc),expected:id)]
        } else {
            try await listing(doc.path,parameters:doc.query,key:"items",tokenKey:"page_token",count:20) { blocks,index,more in
                for block in blocks {
                    let item = try doc.project(block)
                    guard let id = item["id"]?.stringValue, ids.insert(id).inserted else {
                        throw ServiceTransportError.pagination
                    }
                    if target == index { rows.append(item) }
                }
                if index == target && more { next = index + 1 }
                return target == index
            }
        }
        guard try await selectedFile("docx") == file else { throw ComponentAdapterError.denied }
        return result(rows,next:next,extra:doc.metadata)
    }

    func append(_ file: LarkFile) async throws -> CJ {
        guard caller == "view", operation == "append",
              let text = input["text"]?.stringValue, text.utf8.count <= 4000,
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              text.rangeOfCharacter(from:CharacterSet.controlCharacters.union(.newlines)) == nil
        else { throw ComponentAdapterError.invalid }
        let doc = try await document(file)
        guard input["document"] == .string(doc.title),
              input["revision"] == .string(String(doc.revision)),
              input["version"] == .string(doc.version) else { throw ComponentAdapterError.conflict }
        let run = CJ.object(["text_run":.object(["content":.string(text)])])
        let child = CJ.object(["block_type":.int(2),"text":.object(["elements":.array([run])])])
        let body = CJ.object(["children":.array([child]),"index":.int(-1)])
        let query = doc.query + [.init(name:"client_token",value:requestID.uuidString)]
        let reply = try await request(.post(body),doc.path + [file.id,"children"],query)
        // Never resubmit after a lost response. A provider acknowledgement
        // alone cannot establish that this exact child is still readable.
        guard let revision = reply["document_revision_id"]?.intValue, revision > doc.revision,
              let children = reply["children"]?.arrayValue, children.count == 1,
              let id = children[0]["block_id"]?.stringValue, Self.valid(id),
              try await selectedFile("docx") == file else { throw ComponentAdapterError.unknown }
        let current = try await document(file)
        guard current.revision >= revision else { throw ComponentAdapterError.unknown }
        let raw = try await single(id,current)
        let item = try current.project(raw,expected:id)
        guard raw["parent_id"] == .string(file.id), raw["block_type"] == .int(2),
              let elements = raw["text"]?["elements"]?.arrayValue,
              elements.allSatisfy({ $0["text_run"]?["content"]?.stringValue != nil }),
              elements.compactMap({ $0["text_run"]?["content"]?.stringValue }).joined().utf8.elementsEqual(text.utf8),
              item["title"] == .string(text) else { throw ComponentAdapterError.unknown }
        var extra = current.metadata
        extra["id"] = .string(id)
        extra["verified"] = .bool(true)
        return result([item],extra:extra)
    }
}
