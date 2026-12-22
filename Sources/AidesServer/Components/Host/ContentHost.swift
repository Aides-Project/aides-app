import AidesCore
import Foundation

enum ContentHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        guard request.capability == "content", request.action == "render", request.profile == nil,
              request.selector == nil, request.operation["connection"] == nil else { throw ComponentAdapterError.denied }
        guard let input = request.input.objectValue,
              Set(input.keys).isSubset(of:["source","body","mediaType","original"]),
              let source = input["source"]?.stringValue, let body = input["body"]?.stringValue,
              let type = input["mediaType"]?.stringValue,
              input["original"] == nil || input["original"]?.stringValue != nil
        else { throw ComponentAdapterError.invalid }
        let value = try await preview(request,source:source,body:Data(body.utf8),mediaType:type,
                                      original:input["original"]?.stringValue)
        return .object(["contentPreview":value])
    }

    /// Trusted adapters supply bytes after checking the specific message and
    /// each selected resource. The projection itself never issues requests.
    static func preview(_ request: HostRequest, source: String, body: Data, mediaType: String,
                        original: String? = nil, inline: [String:ContentInline] = [:]) async throws -> CJ {
        guard request.caller == "view", request.localModel == nil,
              request.operation["output"]?["properties"]?["contentPreview"]?["type"] == .string("object"),
              (request.capability == "service" && request.action == "read") ||
              (request.capability == "content" && request.action == "render") else { throw ComponentAdapterError.denied }
        try await request.check()
        let result = try await render(source:source,body:body,mediaType:mediaType,original:original,inline:inline,
            directory:Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),check:request.check)
        try await request.check()
        return result
    }

    static func plainText(body: Data, mediaType: String) throws -> String {
        try ContentProjection(body:body,mediaType:mediaType).plainText
    }

    static func render(source: String, body: Data, mediaType: String, original: String? = nil,
                       inline: [String:ContentInline] = [:], directory: URL?,
                       check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        guard source.utf8.count <= 512, !source.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              ComponentContentText.safe(source,multiline:false) else { throw ComponentAdapterError.invalid }
        let document = try ContentProjection(body:body,mediaType:mediaType,original:original,inline:inline)
        var blocks = [CJ]()
        var blocked = document.blocked
        var bitmapBudget = 400 << 10
        for block in document.blocks {
            switch block {
            case .text(let text): blocks.append(.object(["text":.string(text)]))
            case .item(let text): blocks.append(.object(["item":.string(text)]))
            case .link(let target): blocks.append(.object(["link":.string(target.url.absoluteString)]))
            case .image(let image):
                try await check()
                guard let directory, bitmapBudget > 0 else { blocked = true; continue }
                let job = FormatInvocation(previewHandle:"inline", type:image.mediaType == "image/png" ? "png" : "jpeg", page:1)
                do {
                    let bitmap = try await FormatCapacity.shared.withSlot {
                        try await job.run([image.data],directory:directory,timeout:.seconds(3),check:check).result
                    }
                    try await check()
                    let size = try JSONEncoder().encode(bitmap).count
                    guard size <= bitmapBudget else { blocked = true; continue }
                    bitmapBudget -= size
                    blocks.append(.object(["image":bitmap]))
                } catch let error as ComponentAdapterError where [.limit,.invalid,.unavailable,.failed].contains(error) {
                    // Invalid media must not make the rest of a message unreadable.
                    try await check()
                    blocked = true
                }
            }
        }
        let result = CJ.object(["version":.int(1),"source":.string(source),"untrusted":.bool(true),
                                "blocked":.bool(blocked),"blocks":.array(blocks)])
        guard try JSONEncoder().encode(result).count <= 960 << 10 else { throw ComponentAdapterError.limit }
        return result
    }
}
