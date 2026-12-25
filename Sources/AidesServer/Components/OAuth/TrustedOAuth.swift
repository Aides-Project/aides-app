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
    }

    static func registration(_ service: Service) -> Registration? { nil }
}
