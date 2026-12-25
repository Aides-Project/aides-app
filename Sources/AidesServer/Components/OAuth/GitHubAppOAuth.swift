import AidesCore
import Foundation

/// This connector also accepts an explicitly supplied PAT via the legacy HTTP
/// binding. Only its reviewed installation may enter the device grant path.
enum GitHubAppOAuth {
    static let id = "githubapp"
    static let entry = "repository"
    static let declaration = "account"
    static let origin = "https://api.github.com"
    static let scopes: Set<String> = ["pulls.read", "pulls.write", "checks.read"]

    #if DEBUG
    @TaskLocal static var reviewed = TrustedOAuth.registration(.github)
    #else
    static let reviewed = TrustedOAuth.registration(.github)
    #endif

    static var appID: Int? { reviewed?.github?.appID }

    static func trusted(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard package.installation == installation, package.generation != nil,
              let source = package.github, source.official, source.repositoryID == 1499018149,
              source.repository == "Aides-Project/comp-github", package.manifest.id == "github",
              source.version == package.manifest.version, source.digest == package.digest,
              source.digest == package.source,
              let connector = package.manifest.connectors?.first(where: { $0.id == entry }),
              let definition = package.definitions?[connector.entry],
              definition["connections"]?.list.count == 1,
              definition["connections"]?.list.first?["id"] == .string(declaration),
              definition["connections"]?.list.first?["origin"] == .string(origin),
              definition["operations"]?.list.contains(where: {
                  $0["connection"] == .string(declaration) &&
                  $0["execution"]?["adapter"] == .string("http") &&
                  $0["execution"]?["method"] == .string("GET") &&
                  $0["execution"]?["url"]?.text.hasPrefix(origin + "/repos/") == true
              }) == true else { return false }
        return true
    }

    static func validate(_ account: HostAccount, package: InstalledComponent) throws {
        guard account.origin == origin, account.entry == entry, account.declaration == declaration,
              account.method == "oauth", account.endpoint == nil, !account.privateNetwork,
              !account.scopes.isEmpty, account.scopes.isSubset(of:scopes),
              account.subject == "oauth" || validSubject(account.subject),
              trusted(package,installation:account.installation)
        else { throw ComponentAdapterError.denied }
    }

    static func validSubject(_ value: String) -> Bool {
        guard let id = Int(value) else { return false }
        return id > 0 && id < 1 << 53 && String(id) == value
    }
}
