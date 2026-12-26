import AidesCore
import Foundation

extension EcoN08 {
    // Enable only after auditing the authenticated descriptor, registration
    // endpoint and structured field-ID response for this installation.
    static let reviewed: (oauth: MCPAuthorization, pin: String)? = nil

    static var reviewedMCP: [MCPAuthorization] {
        guard let review = reviewed, review.oauth.hasInstallerReview,
              review.oauth.id == "airtableagent", case .dynamic = review.oauth.client,
              review.oauth.resource == "https://mcp.airtable.com/mcp",
              review.oauth.scopes == ["schema":"schema.bases:read","read":"data.records:read"],
              review.pin.wholeMatch(of:/[a-f0-9]{64}/) != nil else { return [] }
        return [review.oauth]
    }

    static func mcp(_ scope: AirtableScope, pin: String?,
                    send: @Sendable ([String:CJ], String) async throws -> CJ) async throws -> CJ {
        guard let pin, pin.wholeMatch(of:/[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.unavailable }
        let args: [String:CJ] = ["baseId":.string(scope.base), "tableId":.string(scope.table),
                                 "view":.string(scope.view), "fields":.array(scope.fields.map(CJ.string)),
                                 "maxRecords":.int(10)]
        let result = try await send(args, pin)
        guard result["isError"] == nil || result["isError"] == .bool(false),
              let body = result["structuredContent"], body["baseId"] == .string(scope.base),
              body["tableId"] == .string(scope.table), body["view"] == .string(scope.view),
              let visible = body["visibleFieldIds"]?.strings, Set(scope.fields).isSubset(of:visible),
              let rows = body["records"]?.arrayValue, rows.count <= 10 else { throw ComponentAdapterError.denied }
        var seen = Set<String>()
        let items: [CJ] = try rows.map { row in
            let id = try row.field("id")
            guard AirtableScope.valid(id,"rec"), seen.insert(id).inserted,
                  let fields = row["fields"]?.objectValue, Set(fields.keys).isSubset(of:scope.fields)
            else { throw ComponentAdapterError.denied }
            let cells: [String] = try scope.fields.compactMap { key in
                guard let value = fields[key] else { return nil }
                switch value {
                case .string, .number, .bool, .null:
                    return key + " = " + String(decoding:try JSONEncoder.sortedComponent(value), as:UTF8.self)
                default: return nil
                }
            }
            return .object(["id":.string(id),"cells":.string(cells.joined(separator:"\n"))])
        }
        // This channel is always an excerpt. Never issue writes or silently
        // continue through a Web API connection.
        let output = CJ.object(["resource":.string(scope.resource), "items":.array(items),
                                "status":.string("partial"), "asOf":.string(Date.now.ISO8601Format())])
        guard try JSONEncoder().encode(output).count < 32_000 else { throw ComponentAdapterError.limit }
        return output
    }
}
