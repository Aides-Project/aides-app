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
            case .instance: ccText("Check the public HTTPS address of your Mastodon server.", "请检查 Mastodon 实例的公共 HTTPS 地址。")
            case .version: ccText("This connection requires Mastodon 4.3 or later.", "连接需要 Mastodon 4.3 或更高版本。")
            case .metadata: ccText("Could not verify the instance’s sign-in endpoints. Ask its administrator to check OAuth discovery and S256 support.",
                                   "无法验证实例的登录地址。请联系管理员检查 OAuth 服务发现和 S256 支持。")
            case .scopes: ccText("This instance does not support the selected permissions. Review your selection.", "实例不支持所选权限，请检查权限选择。")
            case .registration: ccText("Could not register Aides on this instance. Check whether app registration is allowed.", "无法在此实例注册 Aides，请确认实例是否允许应用注册。")
            case .rateLimited: ExternalServiceState.rateLimited.message
            }
        }
    }
}
