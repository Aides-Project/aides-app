import AidesCore
import Foundation

extension GmailMail {
    static func decode(_ raw: String, limit: Int) throws -> Data {
        guard raw.utf8.count <= ((limit + 2) / 3) * 4 else { throw ComponentAdapterError.limit }
        let base = raw.replacingOccurrences(of:"_",with:"/").replacingOccurrences(of:"-",with:"+")
        guard let bytes = Data(base64Encoded:base + String(repeating:"=",count:(4 - base.utf8.count % 4) % 4)),
              bytes.count <= limit else { throw ComponentAdapterError.invalid }
        return bytes
    }

    static func parts(_ message: CJ) throws -> [CJ] {
        var budget = ContentPartBudget(), leaves = [CJ]()
        func visit(_ item: CJ, depth: Int, blocked: Bool) throws {
            guard let size = item["body"]?["size"]?.intValue,
                  let children = (item["parts"] ?? .array([])).arrayValue else { throw ComponentAdapterError.invalid }
            try budget.consume(depth:depth,bytes:size)
            let mime = try item.field("mimeType").lowercased()
            if children.isEmpty {
                if !blocked { leaves.append(item) }
                return
            }
            let skip = try blocked || !mime.hasPrefix("multipart/") || item["filename"]?.text.isEmpty == false
                || header(item,"Content-Disposition").lowercased().contains("attachment")
            for child in children { try visit(child,depth:depth+1,blocked:skip) }
        }
        guard let payload = message["payload"] else { throw ComponentAdapterError.invalid }
        try visit(payload,depth:0,blocked:false)
        return leaves
    }

    static func body(_ row: CJ) throws -> (Data,String) {
        let leaves = try parts(row)
        for type in ["text/plain","text/html"] {
            for item in leaves where item["mimeType"]?.text.lowercased() == type {
                guard item["filename"]?.text.isEmpty != false, let body = item["body"], body["attachmentId"] == nil,
                      try !header(item,"Content-Disposition").lowercased().contains("attachment"),
                      let raw = body["data"]?.stringValue else { continue }
                let bytes = try decode(raw,limit:256 << 10)
                guard bytes.count == body["size"]?.intValue, String(data:bytes,encoding:.utf8) != nil
                else { throw ComponentAdapterError.invalid }
                return (bytes,type)
            }
        }
        throw ComponentAdapterError.unavailable
    }

    func open() async throws -> CJ {
        let row = try await selected(full:true)
        guard let payload = row["payload"] else { throw ComponentAdapterError.invalid }
        let (bytes,type) = try Self.body(row)
        let preview = try await ContentHost.preview(session.request,source:"Gmail",body:bytes,mediaType:type)
        return try .object(["status":.string("ok"),"title":.string(Self.display(Self.header(payload,"Subject"))),
                            "contentPreview":preview])
    }
}
