import AidesCore
import Foundation

/// Discovery supplies capabilities, never a navigable destination. Only the
/// user supplies the public instance for this attempt, including on reconnect.
enum MastodonSignIn {
    static let origin = "https://mastodon.invalid"
    static let permissions = ["profile":"profile", "timeline":"read:statuses", "bookmarks":"read:bookmarks",
                              "save":"write:bookmarks", "publish":"write:statuses"]

    static func accepts(_ address: String) -> Bool {
        guard address.utf8.count <= 261, let host = URLComponents(string:address)?.host,
              address == "https://" + host,
              host.wholeMatch(of: #/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/#) != nil,
              let suffix = host.split(separator:".").last, suffix.contains(where:\.isLetter),
              !["localhost","local","internal","lan","home","onion","invalid"].contains(String(suffix)),
              ComponentServiceSource.validInstance(address) else { return false }
        // DNS resolution and address vetting remain the host's responsibility.
        return true
    }

    static func template(_ profile: ComponentJSON) -> Bool {
        profile.fieldID == "mastodon" && profile.text("origin") == origin &&
            profile.text("authorizationURL") == origin + "/oauth/authorize" &&
            profile["requiredScopes"] == .array([.string("profile")]) && markers(profile)
    }

    static func markers(_ value: ComponentJSON) -> Bool {
        value.flag("mastodon") && ["standard","issuer","mcp","ecosystem","native","appLink","clientID",
             "endpoint","resource","scopeSeparator","minimumCapability","deviceFlow"].allSatisfy { value[$0] == nil }
    }

    static func validQuery(_ query: [URLQueryItem]) -> Bool {
        let names: Set<String> = ["client_id","redirect_uri","state","code_challenge","code_challenge_method","response_type","scope"]
        return query.count == names.count && Set(query.map(\.name)) == names &&
            query.allSatisfy { $0.value?.isEmpty == false } &&
            query.contains { $0.name == "code_challenge_method" && $0.value == "S256" } &&
            query.contains { $0.name == "response_type" && $0.value == "code" }
    }

    enum Failure: String, Error {
        case instance, version, metadata, scopes, registration, rateLimited

        var message: String {
            switch self {
            case .instance: L10n.text("Check the public HTTPS address of your Mastodon server.")
            case .version: L10n.text("This connection requires Mastodon 4.3 or later.")
            case .metadata: L10n.text("Could not verify the instance’s sign-in endpoints. Ask its administrator to check OAuth discovery and S256 support.")
            case .scopes: L10n.text("This instance does not support the selected permissions. Review your selection.")
            case .registration: L10n.text("Could not register Aides on this instance. Check whether app registration is allowed.")
            case .rateLimited: ExternalServiceState.rateLimited.message
            }
        }
    }
}
