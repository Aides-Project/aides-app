import AidesCore
import Foundation

struct SearchConsoleAPI: Sendable {
    enum Read: Sendable {
        case sites
        case query(String, CJ)
    }
    struct Throttled: Error { let seconds: Int }

    let scope: SearchConsoleScope
    let now: Date
    let send: @Sendable (Read) async throws -> ServiceResponse

    func get(_ request: Read) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await send(request)
        try Task.checkCancellation()
        if [429, 503].contains(response.status) {
            throw Throttled(seconds: min(253_402_300_799, max(5, response.retryAfter ?? 5)))
        }
        if (500...599).contains(response.status) { throw ComponentAdapterError.unavailable }
        try response.requireSuccess()
        guard response.status == 200, response.body.count <= 2 << 20,
              OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body, path: "searchconsole"),
              value["error"] == nil, value["nextPageToken"] == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    /// Discovery is explicit and view-only. For every report, verify that
    /// the exact site is still readable without exposing the other entries.
    func directory() async throws -> [String:CJ] {
        let value = try await get(.sites)
        guard let rows = (value["siteEntry"] ?? .array([])).arrayValue, rows.count <= 2000
        else { throw ComponentAdapterError.invalid }
        var seen = Set<String>(), permitted = [String:String]()
        for row in rows {
            guard let site = row["siteUrl"]?.stringValue, let level = row["permissionLevel"]?.stringValue,
                  seen.insert(site).inserted else { throw ComponentAdapterError.invalid }
            guard row["platformProperty"] == nil, SearchConsoleScope.allowed(site),
                  ["siteOwner", "siteFullUser", "siteRestrictedUser"].contains(level) else { continue }
            permitted[site] = level
        }
        if let site = scope.site {
            guard permitted[site] != nil else { throw ComponentAdapterError.denied }
            return [:]
        }
        let offset = (scope.page - 1) * 20
        guard offset == 0 || offset < permitted.count else { throw ComponentAdapterError.conflict }
        let items: [CJ] = permitted.sorted(by: { $0.key < $1.key }).dropFirst(offset).prefix(20).map { site, level in
            .object(["resource": .string(site), "site": .string(site), "permission": .string(level)])
        }
        var fields: [String:CJ] = ["status": .string(items.isEmpty ? "empty" : "ok"),
                                  "items": .array(items), "page": .int(scope.page)]
        if offset + items.count < permitted.count { fields["next"] = .int(scope.page + 1) }
        return fields
    }
}
