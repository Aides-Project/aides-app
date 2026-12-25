import AidesCore
import Foundation

struct GitHubAppUser: Sendable, Equatable {
    let id: Int
    let login: String
    var subject: String { String(id) }
}

/// A snapshot for explicit selection. It is never a grant by itself.
struct GitHubAppRepository: Codable, Sendable, Equatable {
    let userID: Int
    let appID: Int
    let installationID: Int
    let ownerID: Int
    let repositoryID: Int
    let owner: String
    let repo: String
    let scopes: Set<String>
    var fullName: String { owner + "/" + repo }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(userID, forKey: .userID)
        try fields.encode(appID, forKey: .appID)
        try fields.encode(installationID, forKey: .installationID)
        try fields.encode(ownerID, forKey: .ownerID)
        try fields.encode(repositoryID, forKey: .repositoryID)
        try fields.encode(owner, forKey: .owner)
        try fields.encode(repo, forKey: .repo)
        try fields.encode(scopes.sorted(), forKey: .scopes)
    }
}

/// Only the GitHub App *user* token is accepted by the two installation
/// endpoints below. Public visibility and GET /repos are not membership tests.
struct GitHubAppAPI: Sendable, CustomReflectable, CustomStringConvertible {
    var description: String { "GitHubAppAPI(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    enum Failure: Error { case permission }

    let access: String
    let transport: ServiceTransport
    let check: @Sendable () async throws -> Void

    func user() async throws -> GitHubAppUser {
        let value = try await get(["user"])
        guard let id = Self.identifier(value["id"]), let login = Self.login(value["login"]),
              value["type"] == nil || value["type"] == .string("User")
        else { throw ComponentAdapterError.denied }
        return GitHubAppUser(id: id, login: login)
    }

    func repositories(appID: Int, subject: String) async throws -> [GitHubAppRepository] {
        try await choices(appID: appID, subject: subject).repositories
    }

    func choices(appID: Int, subject: String) async throws -> (user: GitHubAppUser, repositories: [GitHubAppRepository]) {
        let actor = try await user()
        let rows = try await directory(appID: appID, subject: subject, actor: actor, selection: nil)
            .filter { !$0.scopes.isEmpty }
            .sorted { $0.fullName.lowercased() < $1.fullName.lowercased() }
        return (actor, rows)
    }

    /// Re-fetch membership under this exact installation. A rename, transfer,
    /// reinstall or recycled name requires a new selection before any action.
    @discardableResult
    func verify(_ binding: GitHubAppRepository, appID: Int, subject: String,
                requiring scopes: Set<String>) async throws -> GitHubAppRepository {
        guard !scopes.isEmpty, binding.appID == appID, String(binding.userID) == subject,
              binding.installationID > 0, binding.repositoryID > 0, binding.ownerID > 0
        else { throw ComponentAdapterError.denied }
        let rows = try await directory(appID: appID, subject: subject, actor: user(), selection: binding)
        guard let current = rows.first(where: { $0.repositoryID == binding.repositoryID }),
              current.ownerID == binding.ownerID, current.fullName == binding.fullName
        else { throw ComponentAdapterError.denied }
        guard scopes.isSubset(of: binding.scopes), scopes.isSubset(of: current.scopes)
        else { throw Failure.permission }
        return current
    }

    private func directory(appID: Int, subject: String, actor: GitHubAppUser,
                           selection: GitHubAppRepository?) async throws -> [GitHubAppRepository] {
        guard appID > 0, actor.subject == subject else { throw ComponentAdapterError.denied }
        let installations = try await pages(["user", "installations"], limit: 1000)
        var rows = [GitHubAppRepository]()
        var ids = Set<Int>()
        var names = Set<String>()
        var requests = 0
        for item in installations {
            guard Self.identifier(item["app_id"]) == appID,
                  let installation = Self.identifier(item["id"]),
                  selection == nil || installation == selection?.installationID,
                  item["suspended_at"] == .null, item["suspended_by"] == nil || item["suspended_by"] == .null,
                  ["User", "Organization"].contains(item["target_type"]?.text ?? ""),
                  ["selected", "all"].contains(item["repository_selection"]?.text ?? ""),
                  let ownerID = Self.identifier(item["account"]?["id"]),
                  Self.identifier(item["target_id"]) == ownerID,
                  let owner = Self.login(item["account"]?["login"]),
                  let permissions = item["permissions"], permissions["metadata"] == .string("read")
            else { continue }
            if let selection, selection.ownerID != ownerID || selection.owner != owner {
                throw ComponentAdapterError.denied
            }
            guard requests < 100 else { throw ComponentAdapterError.limit }
            let repos = try await pages(["user", "installations", String(installation), "repositories"], limit: 2000 - ids.count)
            requests += max(1, (repos.count + 99) / 100)
            for repo in repos {
                guard let id = Self.identifier(repo["id"]), ids.insert(id).inserted,
                      Self.identifier(repo["owner"]?["id"]) == ownerID,
                      Self.login(repo["owner"]?["login"]) == owner,
                      let name = repo["name"]?.stringValue, name != ".", name != "..",
                      name.wholeMatch(of: /[a-zA-Z0-9_.-]{1,100}/) != nil,
                      repo["full_name"] == .string(owner + "/" + name),
                      names.insert((owner + "/" + name).lowercased()).inserted
                else { throw ComponentAdapterError.conflict }
                var scopes = Set<String>()
                if repo["permissions"]?["pull"] == .bool(true), repo["disabled"] != .bool(true) {
                    if ["read", "write"].contains(permissions["pull_requests"]?.text ?? "") {
                        scopes.insert("pulls.read")
                    }
                    if permissions["pull_requests"] == .string("write"),
                       repo["permissions"]?["push"] == .bool(true), repo["archived"] == .bool(false) {
                        scopes.insert("pulls.write")
                    }
                    if ["read", "write"].contains(permissions["checks"]?.text ?? "") {
                        scopes.insert("checks.read")
                    }
                }
                rows.append(.init(userID: actor.id, appID: appID, installationID: installation, ownerID: ownerID,
                                  repositoryID: id, owner: owner, repo: name, scopes: scopes))
            }
        }
        try await check()
        return rows
    }

    /// These two REST endpoints use numbered pages. Never follow URLs in
    /// response bodies or Link headers. Reject drift and truncation.
    private func pages(_ path: [String], limit: Int) async throws -> [CJ] {
        var rows = [CJ]()
        var ids = Set<Int>()
        var total: Int?
        for page in 1...20 {
            let body = try await get(path, page: page)
            guard let count = body["total_count"]?.intValue, count >= 0,
                  let items = body[path.last ?? ""]?.arrayValue else { throw ComponentAdapterError.invalid }
            guard count <= limit else { throw ComponentAdapterError.limit }
            guard total == nil || total == count, items.count == min(100, count - rows.count)
            else { throw ComponentAdapterError.conflict }
            total = count
            for item in items {
                guard let id = Self.identifier(item["id"]), ids.insert(id).inserted else {
                    throw ComponentAdapterError.conflict
                }
                rows.append(item)
            }
            if rows.count == count { return rows }
        }
        throw ComponentAdapterError.limit
    }

    private func get(_ path: [String], page: Int? = nil) async throws -> CJ {
        try Task.checkCancellation()
        try await check()
        let endpoint = try ServiceEndpoint(official: "https://api.github.com")
        let query = page.map { [URLQueryItem(name: "per_page", value: "100"), .init(name: "page", value: String($0))] } ?? []
        let url = try endpoint.url(segments: path, query: query)
        let response = try await transport.send(endpoint, url: url, method: "GET",
            headers: ["Accept": "application/vnd.github+json", "Authorization": "Bearer " + access],
            limit: page == nil ? 65536 : 2 << 20, timeout: 15, beforeWrite: check)
        try await check()
        switch response.status {
        case 200: break
        case 403 where response.headers["x-ratelimit-remaining"] == "0" || response.retryAfter != nil,
             429: throw ComponentAdapterError.limit
        case 401, 403, 404: throw ComponentAdapterError.denied
        case 408, 500...599: throw ComponentAdapterError.unavailable
        default: throw ComponentAdapterError.failed
        }
        guard OAuthStandardService.isJSON(response),
              let value = Self.decode(response.body, credential: access), value["error"] == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    /// Never let an echoed bearer reach the picker, an approval, or a runner.
    /// Check both original bytes and JSON-decoded text, including escaped keys.
    static func decode(_ bytes: Data, credential: String) -> CJ? {
        guard !credential.isEmpty, !bytes.contains(Data(credential.utf8)),
              let value = try? ComponentJSONDocument.decode(bytes, path: "github",
                  unsignedNumberKeys: ["id", "app_id", "target_id", "number", "total_count"]),
              !value.containsCredential(credential) else { return nil }
        return value
    }

    private static func identifier(_ field: CJ?) -> Int? {
        // ComponentJSON uses Double. Never accept an ID that might alias
        // another integer when round-tripped through the workspace.
        guard let id = field?.intValue, id > 0, id < 1 << 53 else { return nil }
        return id
    }

    private static func login(_ field: CJ?) -> String? {
        guard let value = field?.stringValue, value.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_-]{0,99}/) != nil
        else { return nil }
        return value
    }
}
