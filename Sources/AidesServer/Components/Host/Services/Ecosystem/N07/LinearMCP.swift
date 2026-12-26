import AidesCore
import Foundation

enum LinearMCP {
    // Only replace after reviewing the authenticated descriptor, input schema,
    // result projection and the separate Linear read-only MCP registration.
    static let reviewedListIssues: String? = nil

    static func search(_ session: ServiceSession, team: String) async throws -> CJ {
        guard let pin = reviewedListIssues else { throw ComponentAdapterError.unavailable }
        let input = session.request.input
        guard session.request.caller == "agent", session.route.operation == "search",
              input["resource"] == nil || input["resource"] == .string(team),
              let title = input["title"]?.stringValue, (1...128).contains(title.utf8.count),
              !title.contains(where: \.isNewline) else { throw ComponentAdapterError.denied }
        let args: [String:CJ] = ["team":.string(try LinearScope.uuid(team)), "query":.string(title),
                                 "limit":.int(12), "includeArchived":.bool(false)]
        let result = try await session.remoteMCP(path:["mcp","readonly"], tool:"list_issues",
                                                 schemaDigest:pin, arguments:args)
        return try project(result, team:team)
    }

    static func project(_ result: CJ, team: String) throws -> CJ {
        let body: CJ
        if let structured = result["structuredContent"] { body = structured }
        else {
            guard let content = result["content"]?.arrayValue, content.count == 1,
                  let text = content.first?["text"]?.stringValue, content.first?["type"] == .string("text"),
                  text.utf8.count <= 262_144 else { throw ComponentAdapterError.invalid }
            body = try ComponentJSONDocument.decode(Data(text.utf8),path:"linear-search",maxDepth:12)
        }
        guard result["isError"] == nil || result["isError"] == .bool(false),
              let issues = body["issues"]?.arrayValue, issues.count <= 12 else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let rows: [CJ] = try issues.map { issue in
            let id = try LinearScope.uuid(issue["id"]?.stringValue)
            guard issue["teamId"] == .string(team), seen.insert(id).inserted else { throw ComponentAdapterError.denied }
            let title = try issue.field("title"), key = try issue.field("identifier")
            guard title.utf8.count <= 1024, key.utf8.count <= 128 else { throw ComponentAdapterError.limit }
            return .object(["id":.string(id),"key":.string(key),"title":.string(title)])
        }
        let more = body["hasNextPage"] != .bool(false)
        return .object(["items":.array(rows),"resource":.string(team),"source":.string("Linear MCP"),
                        "status":.string(more ? "partial" : (rows.isEmpty ? "empty" : "ok")),
                        "next":.string(""),"asOf":.string(Date.now.ISO8601Format())])
    }
}
