import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesDesktop

struct OAuthLoopbackReceiverTests {
    private typealias Listener = OAuthLoopbackReceiver
    private let state = String(repeating: "s", count: 64)
    private let issuer = "https://service.example"
    private let path = "/oauth/demo"
    private let chatPath = "/auth/callback"
    private let chatIssuer = "https://auth.openai.com"

    private func authorization(_ listener: Listener, chat: Bool = false) throws -> URL {
        var parts = try #require(URLComponents(string: chat ? chatIssuer + "/api/accounts/authorize" : issuer + "/authorize"))
        parts.queryItems = [
            .init(name: "redirect_uri", value: "http://127.0.0.1:\(listener.port)" + (chat ? chatPath : path)),
            .init(name: "state", value: state), .init(name: "client_id", value: "fixture"),
            .init(name: "response_type", value: "code"), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: String(repeating: "x", count: 43))
        ]
        return try #require(parts.url)
    }

    @Test func componentUsesExactTargetAndOneShotBuffer() async throws {
        let listener = try await Listener(.component, timeout: .seconds(10))
        defer { listener.close() }
        let target = path + "?state=" + state + "&iss=" + issuer + "&code=x%2By"
        let browser = Browser(port: listener.port)
        #expect(browser.get(target)?.contains("400 Bad Request") == true)
        try listener.arm(authorizationURL: authorization(listener), callbackPath: path, issuer: issuer)
        let page = try #require(browser.get(target))
        #expect(page.contains("200 OK") && page.contains("no-store") && page.contains("no-referrer"))
        #expect(!page.contains(state) && !page.contains("x+y") && !page.contains("x%2By"))
        let reply = try await listener.receive()
        #expect(!reply.denied && reply.code == "x+y" && reply.issuer == issuer)
        #expect(reply.rawTarget == target && reply.state == state)
        await #expect(throws: Listener.Failure.invalidRequest) { try await listener.receive() }
        #expect(browser.get(target)?.contains("200 OK") != true)
    }

    #if DEBUG
    @Test func browserReceivesOnlyTheLocalizedStatusFromTheInitiatingSession() async throws {
        let domain = "aides.tests.callback." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let localization = DesktopLocalization(preferences: defaults)
        let cases: [(AppLanguage, String, String)] = [
            (.english, "Return to Aides to continue.", "Invalid callback."),
            (.simplifiedChinese, "请返回 Aides 继续。", "回调无效。")
        ]
        for language in AppLanguage.allCases {
            let success = L10n.text("Return to Aides to continue.", id: "oauth.loopback.continue", language: language)
            let invalid = L10n.text("Invalid callback.", id: "oauth.loopback.invalid", language: language)
            if let known = cases.first(where: { $0.0 == language }) {
                #expect(success == known.1 && invalid == known.2)
            }
            #expect(!invalid.isEmpty && !success.isEmpty && invalid != success)
            localization.language = language
            let listener = try await DesktopLocalization.$shared.withValue(localization) {
                try await Listener(.component, timeout: .seconds(10))
            }
            defer { listener.close() }
            localization.language = language == .english ? .simplifiedChinese : .english
            let browser = Browser(port: listener.port)
            let target = path + "?state=" + state + "&iss=" + issuer + "&code=fixture"
            let denied = try #require(browser.get(target))
            #expect(denied.contains("400 Bad Request"))
            #expect(denied.hasSuffix("\r\n\r\n" + invalid))
            #expect(!denied.contains(state) && !denied.contains("fixture"))
            try listener.arm(authorizationURL: authorization(listener), callbackPath: path, issuer: issuer)
            let accepted = try #require(browser.get(target))
            #expect(accepted.contains("200 OK"))
            #expect(accepted.hasSuffix("\r\n\r\n" + success))
            #expect(accepted.lowercased().contains("content-length: \(success.utf8.count)\r\n"))
            #expect(!accepted.contains(state) && !accepted.contains("fixture"))
            let reply = try await listener.receive()
            #expect(reply.rawTarget == target && reply.code == "fixture")
        }
    }
    #endif

    @Test func chatGPTRequiresItsOwnOriginAndReturnsIssuedClient() async throws {
        let listener = try await Listener(.chatGPT, timeout: .seconds(10))
        defer { listener.close() }
        try listener.arm(authorizationURL: authorization(listener, chat: true))
        let browser = Browser(port: listener.port)
        let target = chatPath + "?state=" + state + "&code=example&client_id=fixture"
        #expect(browser.get(target + "&iss=" + issuer)?.contains("400") == true)
        #expect(browser.get(target + "&client_id=x")?.contains("400") == true)
        #expect(browser.get(target.replacingOccurrences(of: chatPath, with: path))?.contains("400") == true)
        #expect(browser.get(target + "&iss=" + chatIssuer)?.contains("200 OK") == true)
        let reply = try await listener.receive()
        #expect(reply.issuedClient == "fixture" && reply.issuer == chatIssuer && reply.code == "example")
    }

    @Test func rejectsMalformedTargetsWithoutBurningTheChallenge() async throws {
        let listener = try await Listener(.component, timeout: .seconds(10))
        defer { listener.close() }
        try listener.arm(authorizationURL: authorization(listener), callbackPath: path, issuer: issuer)
        let browser = Browser(port: listener.port)
        let base = path + "?state=" + state
        let valid = base + "&iss=" + issuer + "&code=fixture"
        for bad in [
            base, base + "&code=fixture", base + "&iss=" + issuer + "&error=", valid + "&code=fixture",
            valid + "&%73tate=" + state, valid + "&%69ss=" + issuer, valid + "&error=denied",
            valid + "&access_token=unexpected", valid + "&refresh_token=unexpected", valid + "&id_token=unexpected",
            valid + "&extra=1&extra=2", valid + "#fragment", valid + "%00", valid + "+", valid + "%zz",
            valid.replacingOccurrences(of: path, with: path + "/"),
            valid.replacingOccurrences(of: path, with: "/oauth/%64emo"),
            valid.replacingOccurrences(of: state, with: "other"),
            valid.replacingOccurrences(of: issuer, with: issuer + "/"),
            valid + String(repeating: "x", count: 8192)
        ] {
            let status = browser.get(bad)?.prefix(12)
            #expect(status == "HTTP/1.1 400")
        }
        #expect(browser.get(valid, method: "POST")?.contains("400") == true)
        #expect(browser.get(valid, host: "localhost:\(listener.port)")?.contains("400") == true)
        #expect(browser.get(valid, host: "127.0.0.1")?.contains("400") == true)
        #expect(browser.get(valid, headers: "Content-Length: 0\r\n")?.contains("400") == true)
        #expect(browser.get(valid, headers: "Host: 127.0.0.1:\(listener.port)\r\n")?.contains("400") == true)
        #expect(browser.get(valid)?.contains("200 OK") == true)
        #expect(try await listener.receive().code == "fixture")
    }

    @Test func competingPortBindFailsAndOnlyOneConcurrentResponseWins() async throws {
        let listener = try await Listener(.component, timeout: .seconds(10))
        defer { listener.close() }
        let browser = Browser(port: listener.port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        let result = browser.address { Darwin.bind(fd, $0, $1) }
        let failure = errno
        #expect(result == -1 && failure == EADDRINUSE)
        try listener.arm(authorizationURL: authorization(listener), callbackPath: path)
        let target = path + "?state=" + state + "&code=fixture"
        #expect(browser.get(target + "&iss=" + issuer)?.contains("400") == true)
        let waiter = Task { try await listener.receive() }
        let accepted = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 { group.addTask { browser.get(target)?.contains("200 OK") == true } }
            var accepted = 0
            for await value in group where value { accepted += 1 }
            return accepted
        }
        #expect(accepted == 1)
        #expect(try await waiter.value.code == "fixture")
    }

    @Test func denialDoesNotExposeProviderTextAndDoesNotCancelAdjacentFlows() async throws {
        let chat = try await Listener(.chatGPT, timeout: .seconds(10))
        defer { chat.close() }
        let other = try await Listener(.component, timeout: .seconds(10))
        defer { other.close() }
        #expect(chat.port != other.port)
        try chat.arm(authorizationURL: authorization(chat, chat: true))
        try other.arm(authorizationURL: authorization(other), callbackPath: path)
        let target = chatPath + "?state=" + state + "&error=access_denied&error_description=synthetic"
        let text = try #require(Browser(port: chat.port).get(target))
        #expect(text.contains("200 OK") && !text.contains("synthetic") && !text.contains(state))
        let result = try await chat.receive()
        #expect(result.denied && result.code == nil && result.issuer == nil)
        let valid = path + "?state=" + state + "&code=fixture"
        #expect(Browser(port: other.port).get(valid)?.contains("200 OK") == true)
        #expect(try await other.receive().code == "fixture")
    }

    @Test func timeoutAndCancellationTearDownEvenWhenNoResponseArrives() async throws {
        let cancelled = try await Listener(.component, timeout: .seconds(10))
        try cancelled.arm(authorizationURL: authorization(cancelled), callbackPath: path)
        let waiter = Task { try await cancelled.receive() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        await #expect(throws: CancellationError.self) { try await cancelled.receive() }
        let expired = try await Listener(.component, timeout: .milliseconds(300))
        try expired.arm(authorizationURL: authorization(expired), callbackPath: path)
        await #expect(throws: Listener.Failure.timedOut) { try await expired.receive() }
        let target = path + "?state=" + state + "&code=fixture"
        #expect(Browser(port: cancelled.port).get(target) == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(Browser(port: expired.port).get(target) == nil)
    }

    @Test func explicitCloseAndReleaseClearUnusedResultsAndListeners() async throws {
        let listener = try await Listener(.component)
        try listener.arm(authorizationURL: authorization(listener), callbackPath: path)
        let target = path + "?state=" + state + "&code=fixture"
        #expect(Browser(port: listener.port).get(target)?.contains("200 OK") == true)
        listener.close()
        listener.close()
        await #expect(throws: CancellationError.self) { try await listener.receive() }
        var dropped: Listener? = try await Listener(.component)
        let port = try #require(dropped?.port)
        dropped = nil
        try await Task.sleep(for: .milliseconds(50))
        #expect(Browser(port: port).get(target) == nil)
    }

    @Test func rejectsServerChallengesWithWrongOriginPortPathStateOrPKCE() async throws {
        let chat = try await Listener(.chatGPT)
        defer { chat.close() }
        let page = try authorization(chat, chat: true).absoluteString
        for bad in [
            page + "&state=extra", page + "#fragment", page + "&client_secret=secret",
            page + "&access_token=unexpected", page + "&response_mode=form_post",
            page.replacingOccurrences(of: "https:", with: "http:"),
            page.replacingOccurrences(of: chatIssuer, with: issuer),
            page.replacingOccurrences(of: chatPath, with: path),
            page.replacingOccurrences(of: String(chat.port), with: "1"),
            page.replacingOccurrences(of: "S256", with: "plain"),
            page.replacingOccurrences(of: state, with: "short")
        ] {
            let address = try #require(URL(string: bad))
            #expect(throws: Listener.Failure.invalidRequest) { try chat.arm(authorizationURL: address) }
        }
        try chat.arm(authorizationURL: authorization(chat, chat: true))
        #expect(throws: Listener.Failure.invalidRequest) { try chat.arm(authorizationURL: authorization(chat, chat: true)) }
        let component = try await Listener(.component)
        defer { component.close() }
        #expect(throws: Listener.Failure.invalidRequest) {
            try component.arm(authorizationURL: authorization(component), callbackPath: path, issuer: chatIssuer)
        }
        #expect(throws: Listener.Failure.invalidRequest) {
            try component.arm(authorizationURL: authorization(component, chat: true), callbackPath: chatPath)
        }
    }
}

/// Raw local test client so malformed Host, headers, and target are not
/// normalized by a URL loader. Never follows redirects or consults a proxy.
private struct Browser {
    let port: Int

    func get(_ target: String, method: String = "GET", host: String? = nil, headers: String = "") -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0,
              address({ connect(fd, $0, $1) }) == 0 else { return nil }
        let authority = host ?? "127.0.0.1:\(port)"
        let request = "\(method) \(target) HTTP/1.1\r\nHost: \(authority)\r\n\(headers)\r\n"
        let count = request.utf8.count
        guard request.withCString({ send(fd, $0, count, 0) }) == count else { return nil }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 2048)
        while data.count < 4096 {
            let count = recv(fd, &bytes, 2048, 0)
            guard count > 0 else { break }
            data.append(bytes, count: count)
        }
        return String(data: data, encoding: .utf8)
    }

    func address(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        let size = MemoryLayout<sockaddr_in>.size
        var address = sockaddr_in()
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }
}

extension OAuthLoopbackReceiverTests {
    @Test func drivePickerAcceptsOnlySingleItemBrowserConsentAtItsOwnCallback() async throws {
        let listener = try await Listener(.googleDrivePicker,timeout:.seconds(15))
        defer { listener.close() }
        let path = "/oauth/googledrive-picker"
        let scope = "https://www.googleapis.com/auth/drive.file"
        let endpoint = "https://accounts.google.com/o/oauth2/v2/auth"
        let base = endpoint + "?client_id=1234-test.apps.googleusercontent.com&state=" + state +
            "&response_type=code&code_challenge_method=S256&code_challenge=" + String(repeating:"a",count:43) +
            "&redirect_uri=http://127.0.0.1:\(listener.port)" + path + "&scope=" + scope +
            "&prompt=consent&trigger_onepick=true&allow_folder_selection=true"
        let complete = base + "&access_type=online&allow_multiple=false&include_granted_scopes=false"
        for bad in [base,complete.replacingOccurrences(of:"online",with:"offline"),complete + "&scope=openid",
                    complete.replacingOccurrences(of:"allow_multiple=false",with:"allow_multiple=true"),
                    complete.replacingOccurrences(of:"include_granted_scopes=false",with:"include_granted_scopes=true"),
                    complete + "&login_hint=extra",complete + "&client_secret=extra",
                    complete.replacingOccurrences(of:endpoint,with:issuer),complete.replacingOccurrences(of:path,with:"/oauth/googledrive"),
                    complete.replacingOccurrences(of:"onepick=true",with:"onepick=false")] {
            let url = try #require(URL(string:bad))
            #expect(throws:Listener.Failure.invalidRequest) { try listener.arm(authorizationURL:url) }
        }
        try listener.arm(authorizationURL:#require(URL(string:complete)))
        let browser = Browser(port:listener.port)
        let target = path + "?state=" + state + "&scope=" + scope + "&code=synthetic&picked_file_ids=Ab_cd"
        for bad in [target + ",another",target + "&access_token=secret",target + "&iss=https://other.example",
                    target + "&state=bad",target + "&picked_file_ids=x",target + "&error=access_denied",
                    target.replacingOccurrences(of:scope,with:"openid"),target.replacingOccurrences(of:"Ab_cd",with:"root"),
                    target.replacingOccurrences(of:path,with:"/oauth/googledrive")] {
            #expect(browser.get(bad)?.contains("400") == true)
        }
        let response = try #require(browser.get(target))
        #expect(response.contains("200 OK") && !response.contains("Ab_cd") && !response.contains("synthetic"))
        #expect(try await listener.receive().rawTarget == target)
        #expect(browser.get(target)?.contains("200 OK") != true)
    }
}

extension OAuthLoopbackReceiverTests {
    @Test func officePickerRejectsOtherProjectsAndDriveConsent() async throws {
        for product in GoogleOfficeFile.allCases {
            let listener = try await Listener(.officePicker(product),timeout:.seconds(10))
            defer { listener.close() }
            let scope = "https://www.googleapis.com/auth/drive.file"
            let url = "https://accounts.google.com/o/oauth2/v2/auth?client_id=72001-test.apps.googleusercontent.com&state=" + state +
                "&response_type=code&code_challenge_method=S256&code_challenge=" + String(repeating:"a",count:43) +
                "&redirect_uri=http://127.0.0.1:\(listener.port)" + product.callback + "&scope=" + scope +
                "&prompt=consent&trigger_onepick=true&allow_folder_selection=false" +
                "&access_type=online&allow_multiple=false&include_granted_scopes=false&mimetypes=" + product.mime
            for bad in [url.replacingOccurrences(of:product.mime,with:"text/plain"),
                        url.replacingOccurrences(of:product.callback,with:"/oauth/googledrive-picker"),
                        url.replacingOccurrences(of:"allow_folder_selection=false",with:"allow_folder_selection=true"),
                        url.replacingOccurrences(of:scope,with:scope + "+openid")] {
                let target = try #require(URL(string:bad))
                #expect(throws:Listener.Failure.invalidRequest) { try listener.arm(authorizationURL:target) }
            }
            try listener.arm(authorizationURL:#require(URL(string:url)))
            let browser = Browser(port:listener.port)
            let query = "?state=" + state + "&scope=" + scope + "&code=ok&picked_file_ids=Ab_cd"
            #expect(browser.get("/oauth/googledrive-picker" + query)?.contains("400") == true)
            #expect(browser.get(product.callback + query)?.contains("200 OK") == true)
            #expect(try await listener.receive().rawTarget == product.callback + query)
        }
    }
}

extension OAuthLoopbackReceiverTests {
    private func registration(_ id: String) -> ComponentJSON {
        let airtable = id == "airtable"
        let origin = airtable ? "https://api.airtable.com" : "https://api.zoom.us"
        let login = airtable ? "https://airtable.com/oauth2/v1/authorize" : "https://zoom.us/oauth/authorize"
        let local = airtable ? "schema" : "identity"
        let remote = airtable ? "schema.bases:read" : "user:read:user"
        return .object(["id":.string(id),"origin":.string(origin),"declaration":.string(id),
                        "name":.string(id),"standard":.bool(true),"native":.bool(true),
                        "verifiesIdentity":.bool(true),"minimumCapability":.number(2),
                        "profileEpoch":.number(1),"semanticDigest":.string("synthetic"),
                        "scopes":.array([.string(local)]),"scopeMap":.object([local:.string(remote)]),
                        "externalScopes":.array([.string(remote)]),"callbackPath":.string("/oauth/" + id),
                        "authorizationURL":.string(login)])
    }

    @Test func onlyReviewedNativeAirtableCanSelectTheFixedPort() throws {
        for id in ["airtable","zoom"] {
            let profile = registration(id)
            let expected: Listener.Kind = id == "airtable" ? .airtable : .component
            #expect(try Listener.Kind.service(profile,entry:id) == expected)
            for bad in [profile.updating("native",.bool(false)),profile.updating("issuer",.string("https://airtable.com")),
                        profile.updating("callbackPath",.string("/oauth/other")),profile.updating("standard",nil),
                        profile.updating("authorizationURL",.string("https://other.example/authorize")),
                        profile.updating("origin",.string("https://other.example"))] {
                #expect(throws:Listener.Failure.invalidRequest) { try Listener.Kind.service(bad,entry:id) }
            }
            #expect(throws:Listener.Failure.invalidRequest) { try Listener.Kind.service(nil,entry:id) }
            #expect(throws:Listener.Failure.invalidRequest) { try Listener.Kind.service(profile,entry:id + "agent") }
            let agent = ComponentJSON.object(["id":.string(id + "agent"),"mcp":.bool(true)])
            #expect(try Listener.Kind.service(agent,entry:id + "agent") == .component)
        }
        #expect(try Listener.Kind.service(nil,entry:"legacy") == nil)
    }

    // Keep both attempts in this test. Two parallel tests must not
    // contend for the fixed registration or depend on socket teardown timing.
    @MainActor @Test func airtableDoesNotFallbackOnOccupiedPortAndRequiresExactRedirect() async throws {
        let profile = registration("airtable")
        let listener = try await Listener(.airtable,timeout:.seconds(15))
        defer { listener.close() }
        #expect(listener.port == 43827)
        #expect(listener.port == AirtableOAuth.callbackPort)
        let workspace = ComponentJSON.string(UUID().uuidString)
        let client = ComponentClient(area:nil) { payload in
            #expect(payload["action"] == .string("catalog"))
            return .object(["workspaceID":workspace,"revision":.number(1),"installations":.array([])])
        }
        await client.refresh(force:true)
        let fields: ComponentClient.Payload = ["entry":.string("airtable"),"method":.string("oauth"),
            "declaration":.string("airtable"),"origin":.string("https://api.airtable.com"),"workspaceID":workspace]
        await #expect(throws:Listener.Failure.airtablePortUnavailable) {
            try await client.signIn(fields,at:1,profile:profile) { _ in
                Issue.record("The browser opened despite the occupied callback port.")
                return false
            }
        }
        #expect(!client.busy)
        let path = "/oauth/airtable"
        let challenge = try authorization(listener).absoluteString
            .replacingOccurrences(of:issuer + "/authorize",with:profile.text("authorizationURL"))
            .replacingOccurrences(of:self.path,with:path)
        for bad in [challenge.replacingOccurrences(of:"43827",with:"43828"),
                    challenge.replacingOccurrences(of:"127.0.0.1",with:"localhost"),
                    challenge.replacingOccurrences(of:path,with:"/oauth/airtableagent"),
                    challenge.replacingOccurrences(of:"airtable.com/",with:"other.example/")] {
            let url = try #require(URL(string:bad))
            #expect(throws:Listener.Failure.invalidRequest) { try listener.arm(authorizationURL:url,callbackPath:path) }
        }
        let url = try #require(URL(string:challenge))
        #expect(throws:Listener.Failure.invalidRequest) {
            try listener.arm(authorizationURL:url,callbackPath:path,issuer:"https://airtable.com")
        }
        try listener.arm(authorizationURL:url,callbackPath:path)
        let browser = Browser(port:listener.port)
        let target = path + "?code=demo&state=" + state
        #expect(browser.get(target + "&iss=https://airtable.com")?.contains("400") == true)
        #expect(browser.get(target,host:"127.0.0.1:43828")?.contains("400") == true)
        #expect(browser.get(target)?.contains("200 OK") == true)
        let response = try await listener.receive()
        #expect(response.code == "demo" && response.issuer == nil)

        // The first listener has accepted its sole callback. A second attempt
        // may now reuse the fixed port, but must authenticate its own state.
        let retry = try await Listener(.airtable,timeout:.seconds(15))
        defer { retry.close() }
        let fresh = String(repeating:"t",count:64)
        let secondURL = try #require(URL(string:challenge.replacingOccurrences(of:state,with:fresh)))
        try retry.arm(authorizationURL:secondURL,callbackPath:path)
        #expect(browser.get(target)?.contains("400") == true)
        #expect(browser.get(path + "?error=access_denied&state=" + fresh)?.contains("200 OK") == true)
        let denied = try await retry.receive()
        #expect(denied.denied && denied.code == nil && denied.issuer == nil)
    }
}
