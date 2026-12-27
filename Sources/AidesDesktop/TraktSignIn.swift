import AidesCore
import AppKit
import AuthenticationServices

/// The workspace owns the verifier and credentials. Only the Mac which
/// initiated this attempt receives its HTTPS callback from AuthenticationServices.
struct TraktSignIn: Sendable {
    private static let endpoint = "https://auth.trakt.tv/oauth/authorize"
    private let authorization: URL
    private let state: String

    enum Failure: Error { case unavailable, cancelled, invalidReturn }

    static func accepts(_ profile: ComponentJSON) -> Bool {
        TraktAppLink.isEnabled && profile.fieldID == "trakt" && profile.flag("appLink") &&
        profile.flag("standard") && profile.flag("native") && profile["issuer"] == nil &&
        profile.text("origin") == "https://api.trakt.tv" && profile.text("authorizationURL") == endpoint &&
        profile["scopeMap"] == .object(["public":.string("public")]) &&
        profile["scopes"] == .array([.string("public")]) && profile["deviceFlow"] == nil
    }

    init(url: URL) throws {
        guard let clientID = TraktAppLink.clientID,
              url.absoluteString.hasPrefix(Self.endpoint + "?"),
              let fields = Self.fields(url), fields.count == 6,
              fields["redirect_uri"] == TraktAppLink.redirect, fields["client_id"] == clientID,
              fields["response_type"] == "code",
              fields["code_challenge_method"] == "S256",
              fields["code_challenge"]?.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
              let nonce = fields["state"], nonce.wholeMatch(of: /[A-Za-z0-9_-]{64}/) != nil
        else { throw ComponentAccountAccess.Failure.invalidService }
        authorization = url
        state = nonce
    }

    private static func fields(_ url: URL) -> [String:String]? {
        guard url.absoluteString.utf8.count <= 12_288, url.fragment == nil,
              let parts = URLComponents(url:url,resolvingAgainstBaseURL:false), let items = parts.queryItems
        else { return nil }
        var result = [String:String]()
        for item in items {
            guard !item.name.isEmpty, let value = item.value, !value.isEmpty, result[item.name] == nil,
                  item.name.utf8.allSatisfy({ $0 < 128 }),
                  value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            result[item.name] = value
        }
        return result
    }

    func verifiedTarget(_ url: URL) throws -> String {
        let raw = url.absoluteString
        guard raw.hasPrefix(TraktAppLink.redirect + "?"), let fields = Self.fields(url),
              fields.count == 2, fields["state"]?.utf8.elementsEqual(state.utf8) == true,
              (fields["code"].map { $0.utf8.count <= 8192 } ?? false) || fields["error"] == "access_denied"
        else { throw Failure.invalidReturn }
        return raw
    }

    #if DEBUG
    @TaskLocal static var fixtureBrowser: (@MainActor @Sendable (URL) async throws -> URL)?
    #endif

    @MainActor func receive(from presentation: AppLinkBrowser.Presentation?) async throws -> String {
        try Task.checkCancellation()
        #if DEBUG
        if let fixtureBrowser = Self.fixtureBrowser { return try await verifiedTarget(fixtureBrowser(authorization)) }
        #endif
        guard let window = presentation?.window else { throw Failure.unavailable }
        return try await verifiedTarget(AppLinkBrowser(window: window, service: .trakt).run(authorization))
    }
}
