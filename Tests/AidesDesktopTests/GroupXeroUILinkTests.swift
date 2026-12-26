import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupXeroUILinkTests {
    private let clientID = String(repeating: "A", count: 32)
    private let state = String(repeating: "b", count: 64)
    private let selected = ComponentJSON.array([.string("invoices.read")])
    private let scopes = "accounting.invoices.read%20offline_access%20openid"
    private var profile: ComponentJSON {
        .object([
            "id": .string("xero"), "declaration": .string("xero"), "ecosystem": .string("xero"),
            "origin": .string(XeroAppLink.origin), "authorizationURL": .string(XeroAppLink.authorize),
            "callbackPath": .string(XeroAppLink.path), "verifiesIdentity": .bool(true), "appLink": .bool(true),
            "clientID": .string(clientID), "scopes": .array([.string("invoices.read"), .string("reports.read")]),
            "scopeMap": .object(XeroAppLink.scopeMap.mapValues(ComponentJSON.string)),
            "externalScopes": .array(["accounting.invoices.read", "accounting.reports.profitandloss.read",
                                      "offline_access", "openid"].map(ComponentJSON.string)),
            "requiredScopes": .array([.string("openid"), .string("offline_access")])
        ])
    }

    private var authorization: String {
        XeroAppLink.authorize + "?response_type=code&client_id=" + clientID + "&redirect_uri=" + XeroAppLink.redirect +
            "&scope=" + scopes + "&state=" + state + "&code_challenge_method=S256&code_challenge=" +
            String(repeating: "a", count: 43)
    }

    private var begin: ComponentJSON {
        profile.updating("authorization", .string(authorization))
            .updating("externalScopes", .array(["accounting.invoices.read", "offline_access", "openid"].map(ComponentJSON.string)))
    }

    @Test func unapprovedRegistrationHasNoAlternative() {
        #expect(ReviewedAccountConsent(profile) == nil)
        for candidate in [profile, nil] {
            #expect(throws: (any Error).self) { try OAuthLoopbackReceiver.Kind.service(candidate, entry: "xero") }
            #expect(throws: (any Error).self) {
                try ComponentAccountAccess.verifiedAuthorization(begin, profile: candidate, selected: selected)
            }
        }
    }

    @Test func genericListenerCannotClaimXeroReturnPath() async throws {
        let listener = try await OAuthLoopbackReceiver(.component)
        defer { listener.close() }
        let alternate = authorization.replacingOccurrences(of: XeroAppLink.redirect,
            with: "http://127.0.0.1:\(listener.port)" + XeroAppLink.path)
        #expect(throws: OAuthLoopbackReceiver.Failure.invalidRequest) {
            try listener.arm(authorizationURL: URL(string: alternate)!, callbackPath: XeroAppLink.path)
        }
    }

    #if DEBUG
    @Test func pinnedClientAndPermissionCeiling() throws {
        try XeroAppLink.$fixtureClientID.withValue(clientID) { () throws -> Void in
            #expect(try OAuthLoopbackReceiver.Kind.service(profile, entry: "xero") == nil)
            #expect(try ComponentAccountAccess.verifiedAuthorization(begin, profile: profile, selected: selected).absoluteString == authorization)
            let expanded = authorization.replacingOccurrences(of: scopes, with: scopes + "%20accounting.reports.profitandloss.read")
            let both = profile.updating("authorization", .string(expanded))
            #expect(try ComponentAccountAccess.verifiedAuthorization(both, profile: profile, selected: profile["scopes"]).absoluteString == expanded)
            #expect(throws: (any Error).self) {
                try ComponentAccountAccess.verifiedAuthorization(both, profile: profile, selected: selected)
            }
            let changes: [(String,ComponentJSON?)] = [
                ("appLink", nil), ("deviceFlow", .bool(true)), ("port", .number(8080)),
                ("issuer", .string("https://other.example")), ("clientID", .string(String(repeating:"9",count:32))),
                ("scopeMap", .object([:])), ("requiredScopes", .array([])), ("callbackPath", .string("/oauth/trakt"))
            ]
            for (key, value) in changes {
                #expect(ReviewedAccountConsent(profile.updating(key,value)) == nil)
                #expect(throws: (any Error).self) {
                    try ComponentAccountAccess.verifiedAuthorization(begin.updating(key,value), profile: profile, selected: selected)
                }
            }
            for invalid in [
                authorization + "&client_secret=ignored", authorization + "&state=" + state,
                authorization.replacingOccurrences(of: XeroAppLink.redirect, with: "http://127.0.0.1:8080/oauth/xero"),
                authorization.replacingOccurrences(of: XeroAppLink.redirect, with: "aides://oauth/xero"),
                authorization.replacingOccurrences(of: "login.xero.com", with: "login.xero.com.example"),
                authorization.replacingOccurrences(of: clientID, with: "foreign"),
                authorization.replacingOccurrences(of: "S256", with: "plain"),
                authorization.replacingOccurrences(of: scopes, with: "openid")
            ] {
                #expect(throws: (any Error).self) {
                    try ComponentAccountAccess.verifiedAuthorization(begin.updating("authorization", .string(invalid)),
                                                                     profile: profile, selected: selected)
                }
            }
        }
    }

    @Test func callbackIsBoundToThisAttempt() throws {
        try XeroAppLink.$fixtureClientID.withValue(clientID) {
            let attempt = try XeroSignIn(url: URL(string: authorization)!, selected: selected)
            let root = XeroAppLink.redirect + "?state=" + state
            let ok = root + "&code=sample"
            for approved in [ok, ok + "&session_state=sample&scope=openid+offline_access+accounting.invoices.read",
                             ok + "&scope=" + scopes, root + "&error=access_denied"] {
                #expect(try attempt.verifiedTarget(URL(string: approved)!) == approved)
            }
            for invalid in [
                ok + "&state=" + state, ok + "&error=access_denied", ok + "&access_token=sample", ok + "#fragment",
                ok + "&scope=" + scopes + "%20accounting.reports.profitandloss.read", ok + "&session_state=%00",
                ok + "&session_state=" + String(repeating: "A", count: 513), ok + String(repeating: "x", count: 8192),
                root + "&error=other", root + "&code=", root + "&code=%0A", ok + "&%63ode=doubled",
                ok.replacingOccurrences(of: state, with: "other"), ok.replacingOccurrences(of: "/xero?", with: "/trakt?"),
                ok.replacingOccurrences(of: "aides.dev", with: "aides.dev:443"),
                ok.replacingOccurrences(of: "aides.dev", with: "aides.dev@foreign.example")
            ] {
                #expect(throws: XeroSignIn.Failure.invalidReturn) { try attempt.verifiedTarget(URL(string: invalid)!) }
            }
        }
    }

    enum Mode: CaseIterable { case allowed, denied, lostReceipt, switchedWorkspace, switchedAccount, cancelled, expanded }
    @Test(arguments: Mode.allCases) func oneCallbackPerSession(_ mode: Mode) async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let connection = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        let fields: ComponentClient.Payload = ["workspaceID": workspace, "entry": .string("xero"),
            "method": .string("oauth"), "declaration": .string("xero"), "origin": .string(XeroAppLink.origin),
            "subject": .string("oauth"), "scopes": selected, "reauthorizeConnection": connection]
        let reply = XeroAppLink.redirect + "?state=" + state + (mode == .denied ? "&error=access_denied" : "&code=sample")
        var submitted = 0, cancelled = 0, browsers = 0
        var active = true
        let client = ComponentClient(area: nil) { input in
            if input["action"] == .string("catalog") {
                return .object(["workspaceID": workspace, "revision": .number(1), "installations": .array([])])
            }
            #expect(input["action"] == .string("oauthPoll") && input["flow"] == flow)
            if let target = input["response"] {
                #expect(target == .string(reply))
                submitted += 1
                if mode == .lostReceipt { throw URLError(.timedOut) }
                if mode == .denied { return .object(["denied": .bool(true)]) }
            } else if submitted == 0 { return .object(["pending": .bool(true)]) }
            return .object(["connection": mode == .switchedAccount ? .string(UUID().uuidString) : connection])
        }
        let session = ComponentOAuthSession(current: { active }, begin: { input in
            #expect(input["port"] == nil && input["appLink"] == .bool(true) && input["deviceFlow"] == nil)
            let result = begin.updating("flow", flow)
            return mode == .expanded ? result.updating("externalScopes", profile["externalScopes"]) : result
        }, cancel: { id in
            #expect(id == flow)
            cancelled += 1
        })
        await client.refresh(force: true)
        try await XeroAppLink.$fixtureClientID.withValue(clientID) {
            try await XeroSignIn.$fixtureBrowser.withValue({ url in
                browsers += 1
                #expect(url.absoluteString == authorization)
                if mode == .switchedWorkspace { active = false }
                if mode == .cancelled { throw XeroSignIn.Failure.cancelled }
                return URL(string: reply)!
            }) {
                do {
                    let success = try await client.signIn(fields, at: 1, profile: profile, session: session) { _ in
                        Issue.record("Unexpected generic browser")
                        return false
                    }
                    #expect([Mode.allowed, .lostReceipt, .denied].contains(mode))
                    #expect(success == (mode != .denied))
                    #expect(cancelled == 0 && submitted == 1)
                } catch {
                    guard [.switchedAccount, .switchedWorkspace, .cancelled, .expanded].contains(mode) else { throw error }
                    #expect(cancelled == 1 && submitted == (mode == .switchedAccount ? 1 : 0))
                }
                #expect(browsers == (mode == .expanded ? 0 : 1))
            }
        }
    }
    #endif
}
