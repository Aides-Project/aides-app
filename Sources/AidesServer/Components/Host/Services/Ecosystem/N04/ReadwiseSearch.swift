import AidesCore
import Foundation

/// One host-reviewed Highlights search descriptor. No Reader tools, direct
/// document fetch, remote mutation, arbitrary query fields or REST fallback.
struct ReadwiseSearch: Sendable {
    let tool: String
    let digest: String

    static func run(_ input: CJ, review: Self?,
                    call: @Sendable (String, String, [String:CJ]) async throws -> CJ) async throws -> CJ {
        guard let review, !review.tool.isEmpty, review.digest.wholeMatch(of: /[0-9a-f]{64}/) != nil
        else { throw ComponentAdapterError.unavailable }
        guard input.objectValue?.count == 1, let query = input["query"]?.stringValue,
              (1...240).contains(query.utf8.count), query.rangeOfCharacter(from: .controlCharacters) == nil,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ComponentAdapterError.invalid }
        let reply = try await call(review.tool, review.digest, ["query": .string(query)])
        guard reply["isError"] != .bool(true) else { throw ComponentAdapterError.failed }
        let payload: CJ
        if let value = reply["structuredContent"] { payload = value }
        else {
            guard let content = reply["content"]?.arrayValue, content.count == 1,
                  let block = content.first, block["type"] == .string("text"),
                  let text = block["text"]?.stringValue else { throw ComponentAdapterError.invalid }
            payload = try ComponentJSONDocument.decode(Data(text.utf8), path: "readwise-search")
        }
        guard let hits = payload["results"]?.arrayValue, hits.count <= 200 else { throw ComponentAdapterError.invalid }
        let rows = try hits.prefix(8).map { try ReadwiseV2.project($0) }
        return ReadwiseV2.result(rows, status: hits.count > 8 || payload["next"]?.stringValue != nil ? "partial" : nil)
    }
}
