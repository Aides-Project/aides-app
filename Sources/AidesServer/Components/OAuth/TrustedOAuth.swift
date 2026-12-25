import Foundation

/// Reviewed **public** client identifiers for dedicated host adapters. There is
/// deliberately no Codable conformance, runtime loader, URL or secret field.
enum TrustedOAuth {
    enum Service: String, Sendable {
        case github, gmail, gmailagent, googledrive, googledriveagent
        case outlook, onedrive, cloudflare, vercel
    }

    enum Environment: String, Sendable { case testing, production }

    enum Check: Hashable, Sendable {
        case publicClient, loopbackPKCE, identity, refresh, revocation, distribution
        case deviceFlow, installationSelection
        case humanOnly, limitedUse, standardTier, verifiedDeletion, regionalAccess, adminAccess
        case driveAPI, picker, mcpAPI, agentClient, delegated, scopeMapping, apiPermissions
    }

    /// The scope ceiling is separate from the (potentially much narrower)
    /// per-account selection and the scopes granted by the identity provider.
    struct Review: Sendable {
        let environment: Environment
        let service: Service
        let reference: String
        let checks: Set<Check>
        let scopes: Set<String>
    }

    struct Agent: Sendable {
        let firstObtained: Date
        let pins: [String:String]
        let dailyLimit: Int
        let standardTier: Bool
        let verifiedDeletion: Bool
    }

    struct GitHub: Sendable {
        let appID: Int
        let slug: String
        let owner: String
        let name: String
        let permissions: [String:String]
    }

    struct Registration: Sendable {
        let review: Review
        let clientID: String
        var agent: Agent?
        var github: GitHub?
        var pickerEnabled = false
        var remoteScopes: [String:Set<String>] = [:]

        var scopes: Set<String> { review.scopes }
        var environment: Environment { review.environment }

        func permits(client: String, requested: Set<String>) -> Bool {
            clientID == client && !requested.isEmpty && requested.isSubset(of:scopes)
        }
    }

    struct Entry: Sendable {
        let service: Service
        let registration: Registration
    }

    /// Validate the current row each time. Expired MCP evidence must disable
    /// only its own route, even when the server runs past the review window.
    static func registration(_ service: Service) -> Registration? {
        guard let environment = buildEnvironment else { return nil }
        return Catalog(testing:testing, production:production).registration(service, in:environment)
    }

    struct Catalog {
        let testing: [Entry]
        let production: [Entry]

        func registration(_ service: Service, in environment: Environment, now: Date = .now) -> Registration? {
            let list = environment == .testing ? testing : production
            let matches = list.filter { $0.service == service }
            guard matches.count == 1, let row = matches.first?.registration,
                  row.review.service == service, row.environment == environment, row.valid(now:now)
            else { return nil }
            // The same client cannot cross environments or purposes. Google
            // revocation affects other clients in the same project too.
            let all = testing + production
            guard all.count(where:{ $0.registration.clientID.lowercased() == row.clientID.lowercased() }) == 1
            else { return nil }
            if let project = row.googleProject {
                guard all.count(where:{ $0.registration.googleProject == project }) == 1 else { return nil }
            }
            if let app = row.github {
                guard all.count(where:{ $0.registration.github?.appID == app.appID }) == 1 else { return nil }
            }
            return row
        }

        func valid(now: Date = .now) -> Bool {
            testing.allSatisfy { registration($0.service, in:.testing, now:now) != nil }
                && production.allSatisfy { registration($0.service, in:.production, now:now) != nil }
        }
    }
}
