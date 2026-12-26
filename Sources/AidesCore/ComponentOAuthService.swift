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

    /// These profiles are authorized by their own reviewed providers. Keep
    /// them out of the legacy client registry, including on shared authorities.
    /// An MCP resource must also match its exact reviewed path and installer.
    package static let mcpOrigins = [
        "homeassistant":"https://homeassistant.invalid",
        "hubspot":"https://mcp.hubspot.com",
        "readwiseagent":"https://mcp2.readwise.io",
        "linearagent":"https://mcp.linear.app",
        "airtableagent":"https://mcp.airtable.com",
        "canva":"https://api.canva.com",
        "zoomagent":"https://mcp.zoom.us"
    ]

    private static let ecosystemOrigins = [
        "todoist":"https://api.todoist.com",
        "linear":"https://api.linear.app",
        "airtable":"https://api.airtable.com",
        "dropbox":"https://api.dropboxapi.com",
        "zoom":"https://api.zoom.us",
        "trakt":"https://api.trakt.tv",
        "outlookcalendar":Self.outlook.origin,
        "mstodo":Self.outlook.origin,
        "onenote":Self.outlook.origin,
        "googlecalendar":GoogleDrivePurpose.view.origin,
        "googletasks":"https://tasks.googleapis.com",
        "googledocs":"https://docs.googleapis.com",
        "googlesheets":"https://sheets.googleapis.com",
        "googleslides":"https://slides.googleapis.com",
        "googlecalendaragent":"https://calendarmcp.googleapis.com",
        "googletasksagent":"https://tasksmcp.googleapis.com",
        "googledocsagent":"https://docsmcp.googleapis.com",
        "googlesheetsagent":"https://sheetsmcp.googleapis.com",
        "googleslidesagent":"https://slidesmcp.googleapis.com",
        "youtube":"https://youtube.googleapis.com",
        "googlebookslibrary":"https://books.googleapis.com",
        "blogger":"https://www.googleapis.com",
        "mastodon":"https://mastodon.invalid",
        "xero":XeroAppLink.origin,
        "ga4":"https://analyticsdata.googleapis.com",
        "ga4agent":"https://analyticsdata.googleapis.com",
        "searchconsole":"https://www.googleapis.com",
        "searchconsoleagent":"https://www.googleapis.com",
        "googlehealth":"https://health.googleapis.com"
    ]

    private static let relayOrigins = Dictionary(uniqueKeysWithValues:
        ReviewedRelay.Product.allCases.map { ($0.rawValue,$0.origin) })

    private static func pinnedOrigin(_ id: String) -> String? {
        Self(rawValue:id)?.origin ?? ecosystemOrigins[id] ?? mcpOrigins[id] ?? relayOrigins[id]
    }

    private static let origins = Set(allCases.map(\.origin) + ecosystemOrigins.values + mcpOrigins.values + relayOrigins.values)

    /// Check both the declared service and the effective network destination.
    /// An aliased connector, custom port or trailing DNS dot cannot opt out.
    package static func required(entry: String, declaration: String, origin: String, endpoint: String? = nil) -> Bool {
        if pinnedOrigin(entry.lowercased()) != nil || pinnedOrigin(declaration.lowercased()) != nil { return true }
        // Public Google queries share an authority with private libraries.
        // Only the exact public connector, without a custom endpoint, can
        // reach its separate API-key path. ServiceSourceGrant checks routes.
        if entry == declaration, ["googlebooks","youtubepublic"].contains(entry),
           ComponentServiceSource.source(entry)?.origin == origin, endpoint?.isEmpty != false { return false }
        return [origin,endpoint].compactMap { $0 }.contains { address in
            guard let host = URLComponents(string:address)?.host?.lowercased()
                .trimmingCharacters(in:CharacterSet(charactersIn:".")) else { return false }
            if host == "vercel.com" || host.hasSuffix(".vercel.com") { return true }
            if host == "myshopify.com" || host.hasSuffix(".myshopify.com") { return true }
            return host == "drive.googleapis.com" || origins.contains("https://" + host)
        }
    }

    /// A shared host (e.g. Microsoft Graph) does not imply a shared grant.
    package static func matches(entry: String, declaration: String, origin: String) -> Bool {
        entry == declaration && pinnedOrigin(declaration) == origin
    }
}
