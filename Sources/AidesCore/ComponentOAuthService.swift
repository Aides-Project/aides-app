import Foundation

/// These host services never accept a typed secret. This list is deliberately
/// independent of the installed OAuth clients. Missing approval disables sign-in.
package enum ComponentOAuthService: String, CaseIterable, Sendable {
    case fastmail, outlook, onedrive, gmail, gmailagent, vercel, googledrive, googledriveagent

    package var origin: String {
        switch self {
        case .fastmail: "https://api.fastmail.com"
        case .outlook, .onedrive: "https://graph.microsoft.com"
        case .gmail: "https://gmail.googleapis.com"
        case .gmailagent: "https://gmailmcp.googleapis.com"
        case .googledrive: GoogleDrivePurpose.view.origin
        case .googledriveagent: GoogleDrivePurpose.agent.origin
        case .vercel: "https://api.vercel.com"
        }
    }

    /// Check both the declared service and the effective network destination.
    /// An aliased connector, custom port or trailing DNS dot cannot opt out.
    package static func required(entry: String, declaration: String, origin: String, endpoint: String? = nil) -> Bool {
        if Self(rawValue:entry.lowercased()) != nil || Self(rawValue:declaration.lowercased()) != nil { return true }
        return [origin,endpoint].compactMap { $0 }.contains { address in
            guard let host = URLComponents(string:address)?.host?.lowercased()
                .trimmingCharacters(in:CharacterSet(charactersIn:".")) else { return false }
            if host == "vercel.com" || host.hasSuffix(".vercel.com") { return true }
            return host == "drive.googleapis.com" || allCases.contains { $0.origin == "https://" + host }
        }
    }

    /// A shared host (e.g. Microsoft Graph) does not imply a shared grant.
    package static func matches(entry: String, declaration: String, origin: String) -> Bool {
        entry == declaration && Self(rawValue:declaration)?.origin == origin
    }
}
