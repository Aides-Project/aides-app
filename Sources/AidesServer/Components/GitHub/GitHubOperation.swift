import AidesCore
import Foundation

/// The descriptor can select an operation, never an authenticated URL, header,
/// query parameter or request body. The script runs without a credential.
enum GitHubOperation: String, Sendable {
    case list = "open-pulls", page = "pull-page", inspect, checks, comments, post
    static let origin = "https://api.github.com"

    var scope: String? {
        switch self {
        case .list, .page, .comments: "pulls.read"
        case .checks: "checks.read"
        case .post: "pulls.write"
        case .inspect: nil // Each child has a separate permission check.
        }
    }

    func permits(_ scopes: Set<String>) -> Bool {
        if let scope { return scopes.contains(scope) }
        return !scopes.isDisjoint(with:["checks.read", "pulls.read"])
    }

    init(_ op: CJ, package: InstalledComponent?) throws {
        let denied = ComponentAdapterError.denied
        guard let package, let name = op["id"]?.stringValue, let operation = Self(rawValue:name),
              let e = op["execution"], op["connection"] == .string("account"),
              op["resources"]?.strings == ["repository"],
              Set(op["effects"]?.strings ?? []) == (operation == .post ? ["create","outbound"] : ["read","outbound"])
        else { throw denied }
        self = operation
        if self == .list || self == .inspect {
            guard e["adapter"] == .string("javascript"),
                  e["reads"]?.strings == (self == .list ? ["pull-page"] : ["checks","comments"]) else { throw denied }
            return
        }
        let path: String
        switch self {
        case .page: path = "/pulls"
        case .checks: path = "/commits/{sha}/check-runs"
        case .comments, .post: path = "/issues/{number}/comments"
        default: throw denied
        }
        // Match the existing HTTP decoder. Only pre-0.8 packages have an
        // implicit owner/repo mapping. Always validate an explicit mapping.
        let legacy = try PackageContract.precedes(package.manifest.minAidesVersion ?? "0.5.0","0.8.0")
        guard e["adapter"] == .string("http"), e["method"] == .string(self == .post ? "POST" : "GET"),
              e["url"] == .string(Self.origin + "/repos/{owner}/{repo}" + path),
              BoundService(e,legacy:legacy).fields == ["owner","repo"],
              e["fixed"] == nil, e["bind"] == nil,
              e["refresh"] == nil, e["ifMatch"] == nil,
              (e["body"]?.strings ?? []) == (self == .post ? ["body"] : []) else { throw denied }
    }

    static func validSHA(_ value:String) -> Bool {
        [40,64].contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
        }
    }

    static func id(_ field:CJ?) throws -> Int {
        guard let id = field?.intValue, (1...9_007_199_254_740_991).contains(id) else { throw ComponentAdapterError.denied }
        return id
    }

    static func repository(_ name:String) throws -> [String] {
        let parts = name.components(separatedBy:"/")
        guard parts.count == 2, parts[0].wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,99}/) != nil,
              parts[1].wholeMatch(of: /[A-Za-z0-9_.-]{1,100}/) != nil, ![".",".."].contains(parts[1])
        else { throw ComponentAdapterError.denied }
        return ["repos"] + parts
    }

    func request(_ input: CJ) throws -> (path:[String],query:[URLQueryItem]) {
        let denied = ComponentAdapterError.denied
        let path = try Self.repository(input.field("resource"))
        func pages(_ maxPage:Int, _ maxSize:Int) throws -> [URLQueryItem] {
            guard let page = input["page"]?.intValue, let size = input["per_page"]?.intValue,
                  (1...maxPage).contains(page), (1...maxSize).contains(size) else { throw denied }
            return [.init(name:"page",value:String(page)), .init(name:"per_page",value:String(size))]
        }
        switch self {
        case .list, .inspect: throw denied
        case .page:
            guard input["state"] == .string("open") else { throw denied }
            return (path + ["pulls"], try [.init(name:"state",value:"open")] + pages(8,10))
        case .checks:
            let sha = try input.field("sha")
            guard Self.validSHA(sha) else { throw denied }
            // Earlier signed packages have no pagination fields on checks.
            let single = input["page"] == nil && input["per_page"] == nil
            return (path + ["commits",sha,"check-runs"], single ? [] : try pages(3,10))
        case .comments, .post:
            let number = try Self.id(input["number"])
            return (path + ["issues",String(number),"comments"], self == .post ? [] : try pages(5,20))
        }
    }
}

/// Only hashes of the reviewed target and exact text survive dispatch. An
/// uncertain post fences a new request ID even if the branch has since moved.
struct GitHubCommentReview: Sendable {
    let target: String
    let actor: String
    let identity: Int
    let key: String
    let stamp: String

    init(input:CJ, user:CJ, pull:CJ, requireHead:Bool) throws {
        let name = try input.field("resource")
        _ = try GitHubOperation.repository(name)
        let number = try GitHubOperation.id(input["number"])
        let body = try input.field("body")
        let userID = try GitHubOperation.id(user["id"])
        let login = try user.field("login")
        let prID = try GitHubOperation.id(pull["id"])
        let base = pull["base"]?["repo"]
        let repoID = try GitHubOperation.id(base?["id"])
        let ownerID = try GitHubOperation.id(base?["owner"]?["id"])
        guard login.wholeMatch(of: /[a-zA-Z0-9_-]{1,100}/) != nil,
              !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, body.count <= 1600,
              pull["number"] == .int(number), pull["state"] == .string("open"),
              base?["full_name"]?.stringValue?.lowercased() == name.lowercased(),
              let sha = pull["head"]?["sha"]?.stringValue, GitHubOperation.validSHA(sha),
              (!requireHead && input["sha"] == nil) || input["sha"] == .string(sha)
        else { throw ComponentAdapterError.conflict }
        identity = userID
        target = "https://github.com/\(name)/pull/\(number) · \(sha)"
        actor = "@\(login) · \(userID)"
        key = try TaskBasis.fingerprint([String(userID),String(repoID),String(prID),String(number),body])
        stamp = try TaskBasis.fingerprint([key,actor,target,String(ownerID)])
    }

    static func requireUnresolvedFree(_ key:String, receipts:[UUID:CJ], excluding id:UUID) throws {
        guard !receipts.contains(where: { other,row in
            other != id && row["githubComment"] == .string(key) &&
                (row["status"] == .string("dispatching") || row["status"] == .string("unknown"))
        }) else { throw ComponentAdapterError.unknown }
    }
}
