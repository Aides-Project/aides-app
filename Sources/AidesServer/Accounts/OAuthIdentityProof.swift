import AidesCore
import Foundation

/// A hint for a future sign-in, never a grant. No raw subject, access token,
/// email, dynamic client registration or scope is copied into an identity.
struct OAuthIdentityChoice: Sendable {
    let selected: UUID?
    let known: [UUID:Lease]

    struct Lease: Sendable, Equatable {
        let proof: CJ
        let generation: UUID
        let paused: Bool
    }

    static func proof(_ account: HostAccount, secret: HostAccountSecret, provider: OAuthProvider) throws -> CJ? {
        guard account.method == "oauth", account.entry == provider.connectorEntry,
              provider.accepts(secret,for:account), let namespace = provider.identityNamespace else { return nil }
        return try namespace.proof(subject:account.subject, workspace:account.workspace)
    }
}

struct OAuthIdentityNamespace: Equatable, Sendable {
    static let googleHealth = Self(provider:"Google Health",domain:"google-health")
    static let fastmail = Self(provider:"Fastmail",domain:"fastmail-jmap")

    let provider: String
    let domain: String

    func proof(subject: String, workspace: UUID) throws -> CJ? {
        try HostAccount.validate(subject,limit:512)
        if domain.hasPrefix("xero-"), subject.wholeMatch(of:/[a-f0-9]{32}/) == nil { return nil }
        switch domain {
        case "microsoft-graph":
            let pair = subject.components(separatedBy:":")
            guard pair.count == 2, UUID(uuidString:pair[0])?.uuidString.lowercased() == pair[0],
                  pair[1].wholeMatch(of:/[A-Za-z0-9-]{1,128}/) != nil else { return nil }
        case "hubspot":
            guard subject.wholeMatch(of:/[1-9][0-9]{0,18}:[1-9][0-9]{0,18}/) != nil else { return nil }
        case "mastodon":
            guard subject != "oauth", ComponentServiceSource.source("mastodon")?.validSubject(subject) == true
            else { return nil }
        case "google-health":
            guard subject.wholeMatch(of:/[A-Za-z0-9_-]{1,255}:[A-Za-z0-9_-]{1,255}/) != nil else { return nil }
        case "google":
            guard subject.wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil else { return nil }
        default:
            // A standard profile may use a human label as its lookup field.
            // Never use an email address as a stable identity.
            guard !subject.contains("@") else { return nil }
        }
        // Preserve byte identity even for Unicode canonical equivalents.
        let digest = try TaskBasis.fingerprint([workspace.uuidString,domain,Data(subject.utf8).base64EncodedString()])
        return .object(["v":.int(1),"domain":.string(domain),"digest":.string(digest)])
    }

    func contains(_ proof: CJ) -> Bool {
        proof["v"] == .int(1) && proof["domain"] == .string(domain) &&
            proof["digest"]?.stringValue?.wholeMatch(of:/[a-f0-9]{64}/) != nil
    }
}

extension OAuthProvider {
    /// Only adapters with reviewed identity semantics may link installations.
    /// Profile epochs include the issuer, OAuth client, identity lookup and
    /// permissions. In particular, a pairwise sub never crosses client IDs.
    var identityNamespace: OAuthIdentityNamespace? {
        if isMastodon { return .init(provider:"Mastodon",domain:"mastodon") }
        if id == "hubspot", mcp?.resource == "https://mcp.hubspot.com" {
            return .init(provider:"HubSpot",domain:"hubspot")
        }
        if let standard {
            guard let epoch = profileEpoch,
                  ["sub","subject","id","userid","accountid","uuid"].contains(
                    standard.identityField.lowercased().replacingOccurrences(of:"_",with:"")),
                  let host = URL(string:standard.issuer)?.host else { return nil }
            return .init(provider:host, domain:"standard-\(standard.semanticDigest)-\(epoch)")
        }
        if let ecosystem {
            // Identity hints only. Grants and client registrations remain
            // isolated even for a verified subject reused across products.
            switch ecosystem.family {
            case .google: return id == "googlehealth" ? .googleHealth : .init(provider:"Google",domain:"google")
            case .xero:
                guard let client = registeredClientID, client == XeroAppLink.clientID else { return nil }
                return .init(provider:"Xero",domain:"xero-" + client)
            case .relay:
                // Each independently reviewed product has its own subject
                // domain, even when the regional APIs share an issuer.
                return .init(provider:id,domain:"relay-" + id)
            case .microsoft: return .init(provider:"Microsoft",domain:"microsoft-graph")
            }
        }
        if let github {
            return .init(provider:"GitHub",domain:"github-app-" + github.identityDomain)
        }
        guard id == declaration else { return nil }
        switch id {
        case "outlook","onedrive":
            guard origin == OutlookOAuth.origin,
                  authorizationURL == OutlookOAuth.login + "/common/oauth2/v2.0/authorize" else { return nil }
            return .init(provider:"Microsoft",domain:"microsoft-graph")
        case "gmail","gmailagent","googledrive","googledriveagent":
            guard issuer == "https://accounts.google.com",
                  authorizationURL == "https://accounts.google.com/o/oauth2/v2/auth" else { return nil }
            return .init(provider:"Google",domain:"google")
        case "vercel":
            guard origin == VercelService.origin, authorizationURL == VercelOAuth.authorize,
                  let client = registeredClientID else { return nil }
            return .init(provider:"Vercel",domain:"vercel-" + client)
        case "fastmail":
            guard issuer == JMAPSession.origin, origin == JMAPSession.origin else { return nil }
            return .fastmail
        default: return nil
        }
    }
}
