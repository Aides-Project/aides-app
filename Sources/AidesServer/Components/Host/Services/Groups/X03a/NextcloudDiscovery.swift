import AidesCore
import Foundation

/// A root is the binding's single, decoded, account-relative folder. Paths
/// returned by remote servers and paths entered in a page never select it.
struct NextcloudRoot: Sendable {
    let parts: [String]

    init(uid: String, selector: String) throws {
        guard selector.hasPrefix("/"), selector.utf8.count <= 512,
              try WebDAVPath(uid).parts.count == 1 else { throw ComponentAdapterError.denied }
        let relative = try WebDAVPath(String(selector.dropFirst()), root: true)
        parts = ["remote.php", "dav", "files", uid] + relative.parts
    }
}

extension NextcloudCredential {
    private func query(in site: ServiceInstance, profile: String, path: [String], depth: Int,
                       transport: ServiceTransport,
                       check: @escaping @Sendable () async throws -> Void) async throws -> ServiceResponse {
        let plan = try DAVRead.find(depth: depth).plan(on: site.endpoint, path: path, action: "read",
                                                      headers: [:], profile: profile)
        guard plan.method == "PROPFIND", !plan.mutating else { throw ComponentAdapterError.denied }
        let url = try site.endpoint.url(segments: path, trailingSlash: true)
        var headers = plan.headers
        headers["Authorization"] = authorization
        try await check()
        let result = try await transport.send(site.endpoint, url: url, method: plan.method, headers: headers,
                                              body: plan.body, timeout: 15, beforeWrite: check)
        try await check()
        guard ![password, secret, String(authorization.dropFirst(6))].contains(where: {
            result.body.range(of: Data($0.utf8)) != nil
        }) else { throw ComponentAdapterError.denied }
        return result
    }

    /// Native account setup only. A single level of readable collections,
    /// with no file contents, share targets or externally supplied URLs.
    func folders(in site: ServiceInstance, parent: String, transport: ServiceTransport,
                 check: @escaping @Sendable () async throws -> Void) async throws -> [String] {
        let path = try NextcloudRoot(uid: uid, selector: parent).parts
        let response = try await query(in: site, profile: "nextcloud", path: path, depth: 1,
                                       transport: transport, check: check)
        let page = try DAVPage.parse(response: response, endpoint: site.endpoint, path: path, depth: 1)
        guard let own = page.rows.first(where: { $0.path == path }),
              own.properties["resourcetype"] == "collection", own.canRead else { throw ComponentAdapterError.denied }
        try own.requireReadable()
        let choices = page.rows.compactMap { row -> String? in
            guard row.path.count == path.count + 1, row.canRead, row.properties["resourcetype"] == "collection",
                  (try? row.requireReadable()) != nil else { return nil }
            let choice = "/" + row.path.dropFirst(4).joined(separator: "/")
            guard (try? NextcloudRoot(uid: uid, selector: choice)) != nil else { return nil }
            return choice
        }
        guard !choices.contains(where: { $0.contains(password) || $0.contains(secret) }) else {
            throw ComponentAdapterError.denied
        }
        return choices.sorted()
    }

    func collections(in site: ServiceInstance, profile: String, transport: ServiceTransport,
                     check: @escaping @Sendable () async throws -> Void) async throws -> [DAVRow] {
        guard ["caldav", "carddav"].contains(profile) else { throw ComponentAdapterError.denied }
        let rows = try await DAVClient.discover(in: site, profile: profile, uid: uid) { path, depth in
            try await query(in: site, profile: profile, path: path, depth: depth, transport: transport, check: check)
        }
        guard !rows.contains(where: { row in
            (row.path + Array(row.properties.values)).contains(where: { $0.contains(password) || $0.contains(secret) })
        }) else { throw ComponentAdapterError.denied }
        return rows
    }
}
