import AidesCore
import AppKit

/// The initiating Mac checks the reviewed registration, selected scopes and
/// exact HTTPS return before passing the reply back to the workspace host.
struct XeroSignIn: Sendable {
    enum Failure: Error { case unavailable, cancelled, invalidReturn }
    private let authorization: URL
    private let state: String
    private let scopes: Set<String>

    static func accepts(_ profile: ComponentJSON) -> Bool {
        guard let client = XeroAppLink.clientID,
              profile.fieldID == "xero", profile.text("ecosystem") == "xero",
              profile.text("clientID") == client, profile.flag("appLink"),
              profile.text("origin") == XeroAppLink.origin,
              profile.text("authorizationURL") == XeroAppLink.authorize,
              profile.text("callbackPath") == XeroAppLink.path,
              profile["scopeMap"] == .object(XeroAppLink.scopeMap.mapValues(ComponentJSON.string)),
              let required = ReviewedAccountConsent.scopes(profile["requiredScopes"]),
              Set(required) == XeroAppLink.requiredScopes else { return false }
        return excludesOverrides(profile)
    }

    static func excludesOverrides(_ fields: ComponentJSON) -> Bool {
        ["standard", "native", "issuer", "endpoint", "deviceFlow", "port", "mcp", "resource",
         "scopeSeparator", "redirect_uri", "redirectURI"].allSatisfy { fields[$0] == nil }
    }

    init(url: URL, selected: ComponentJSON?) throws {
        guard let clientID = XeroAppLink.clientID,
              let selection = ReviewedAccountConsent.scopes(selected), selection.contains("invoices.read"),
              Set(selection).isSubset(of: XeroAppLink.scopeMap.keys),
              let fields = Self.fields(url, endpoint: XeroAppLink.authorize), fields.count == 7,
              fields["redirect_uri"] == XeroAppLink.redirect, fields["client_id"] == clientID,
              fields["response_type"] == "code", fields["code_challenge_method"] == "S256",
              fields["code_challenge"]?.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
              let nonce = fields["state"], nonce.wholeMatch(of: /[A-Za-z0-9_-]{64}/) != nil,
              let grant = fields["scope"] else { throw ComponentAccountAccess.Failure.invalidService }
        let expected = XeroAppLink.requiredScopes.union(selection.compactMap { XeroAppLink.scopeMap[$0] })
        guard Self.matches(grant, expected) else { throw ComponentAccountAccess.Failure.invalidService }
        authorization = url
        state = nonce
        scopes = expected
    }

    private static func matches(_ grant: String, _ expected: Set<String>) -> Bool {
        let words = grant.components(separatedBy: " ")
        return words.count == expected.count && Set(words) == expected
    }

    private static func fields(_ url: URL, endpoint: String) -> [String:String]? {
        let raw = url.absoluteString
        guard raw.utf8.count <= 12_288, raw.utf8.starts(with: (endpoint + "?").utf8),
              !raw.contains("#"),
              let parts = URLComponents(string: raw.replacingOccurrences(of: "+", with: "%20"),
                                        encodingInvalidCharacters: false),
              let items = parts.queryItems else { return nil }
        var values = [String:String]()
        for item in items {
            guard item.name.wholeMatch(of: /[a-z_]+/) != nil, values[item.name] == nil,
                  let value = item.value, !value.isEmpty,
                  value.utf8.allSatisfy({ (33...126).contains($0) || (item.name == "scope" && $0 == 32) })
            else { return nil }
            values[item.name] = value
        }
        return values
    }

    func verifiedTarget(_ url: URL) throws -> String {
        guard let reply = Self.fields(url, endpoint: XeroAppLink.redirect),
              reply["state"]?.utf8.elementsEqual(state.utf8) == true else { throw Failure.invalidReturn }
        if reply["error"] == "access_denied", reply.count == 2 { return url.absoluteString }
        guard Set(reply.keys).isSubset(of: ["state","code","scope","session_state"]),
              let code = reply["code"], code.utf8.count <= 8192,
              (reply["session_state"]?.utf8.count ?? 0) <= 512,
              reply["scope"].map({ Self.matches($0, scopes) }) ?? true
        else { throw Failure.invalidReturn }
        return url.absoluteString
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
        return try await verifiedTarget(AppLinkBrowser(window: window, service: .xero).run(authorization))
    }
}
