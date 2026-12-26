import AidesCore
import Foundation

/// Apply the same projection to read results and all synthesized failure
/// states. Required View-only schema fields stay empty on the model boundary.
enum NextcloudAgentMetadata {
    static func project(_ result: CJ) throws -> CJ {
        guard let status = result["status"]?.stringValue,
              let checked = result["asOf"]?.stringValue,
              let rows = result["items"]?.arrayValue, rows.count <= 10 else {
            throw ComponentAdapterError.invalid
        }
        let includeItems = status == "ok" || status == "partial"
        var output: [String:CJ] = [
            "source": .string("Nextcloud"), "status": .string(status), "asOf": .string(checked),
            "path": .string(""), "items": .array(try includeItems ? rows.map(item) : [])
        ]
        if includeItems, let next = result["next"]?.intValue { output["next"] = .int(next) }
        if status == "rateLimited", let delay = result["retryAfter"]?.intValue {
            output["retryAfter"] = .int(delay)
        }
        return .object(output)
    }

    private static func item(_ row: CJ) throws -> CJ {
        guard let code = row["code"]?.intValue else { throw ComponentAdapterError.invalid }
        var fields: [String:CJ] = [
            "name": .string(""), "kind": .string("error"), "size": .int(-1), "modified": .string(""),
            "code": .int(code), "path": .string(""), "etag": .string(""), "detail": .string("")
        ]
        if code == 200, row["kind"] == .string("file") || row["kind"] == .string("folder") {
            guard let name = row["name"]?.stringValue, try WebDAVPath(name).parts.count == 1,
                  let modified = row["modified"]?.stringValue, let size = row["size"]?.intValue else {
                throw ComponentAdapterError.invalid
            }
            _ = try ContentUse.screen(name)
            fields["name"] = .string(name)
            fields["kind"] = row["kind"]
            fields["modified"] = .string(modified)
            fields["size"] = .int(size)
        }
        return .object(fields)
    }
}
