import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentBrowserSignInTests {
    enum Mode: CaseIterable {
        case adminConsent, organizationPolicy
        case success, denied, lostReceipt, unknownResult, invalidDestination, browserFailed, revoked, cancelled
    }

    @Test(arguments:Mode.allCases)
    func initiatorReceivesCallbackAndSubmitsOnce(_ mode: Mode) async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        let connection = ComponentJSON.string(UUID().uuidString)
        let state = String(repeating:"x",count:64)
        let issuer = "https://login.example"
        let microsoft = mode == .adminConsent || mode == .organizationPolicy
        let provider = microsoft ? (mode == .adminConsent ? "outlook" : "onedrive") : "atlas"
        let path = "/oauth/" + provider
        let endpoint = microsoft ? "https://login.microsoftonline.com/common/oauth2/v2.0/authorize" : issuer + "/authorize"
        let remote = microsoft ? ["openid","offline_access","User.Read",provider == "outlook" ? "Mail.ReadBasic" : "Files.Read"] : ["items.read"]
        let local = provider == "outlook" ? "mail.list" : "drive.read"
        let profile = ComponentJSON.object(["id":.string(provider),"standard":.bool(!microsoft),
            "externalScopes":.array(remote.map(ComponentJSON.string)),"profileEpoch":.number(2),
            "semanticDigest":.string("fixture"),"callbackPath":.string(path),
            "authorizationURL":.string(endpoint),"declaration":.string(provider),
            "origin":.string(microsoft ? "https://graph.microsoft.com" : "https://api.example")])
            .updating("issuer",microsoft ? nil : .string(issuer))
            .updating("verifiesIdentity",.bool(microsoft))
            .updating("scopes",microsoft ? .array([.string(local)]) : nil)
        var fields: ComponentClient.Payload = ["method":.string("oauth"),"workspaceID":workspace,
            "origin":profile["origin"]!,"declaration":profile["declaration"]!]
        if microsoft {
            fields["entry"] = .string(provider)
            fields["subject"] = .string("oauth")
            fields["scopes"] = profile["scopes"]
        }
        var port = 0
        var calls = [String]()
        var results = [UUID]()
        var progress = 0
        var opened = 0
        var returning: Task<Bool,Never>?
        let client = ComponentClient(area:nil) { input in
            let action = input["action"]?.stringValue ?? ""
            #expect(input["secret"] == nil && input["authorization"] == nil)
            if action == "catalog" {
                return .object(["workspaceID":workspace,"revision":.number(1),"installations":.array([])])
            }
            #expect(input["workspaceID"] == workspace)
            if action == "oauthBegin" {
                calls.append("begin")
                port = try #require(input["port"]?.intValue)
                #expect(port >= 1024 && input["revision"] == .number(1))
                #expect(input["hostCapabilities"] == HostCapability.advertisement)
                if microsoft {
                    #expect(input["profileEpoch"] == nil && input["semanticDigest"] == nil)
                } else {
                    #expect(input["profileEpoch"] == .number(2) && input["semanticDigest"] == .string("fixture"))
                }
                var url = URLComponents(string:mode == .invalidDestination ? "https://attacker.example" : endpoint)!
                url.queryItems = [
                    .init(name:"redirect_uri",value:"http://127.0.0.1:\(port)" + path),
                    .init(name:"scope",value:remote.joined(separator:" ")),
                    .init(name:"state",value:state),.init(name:"client_id",value:"fixture"),
                    .init(name:"response_type",value:"code"),.init(name:"code_challenge_method",value:"S256"),
                    .init(name:"code_challenge",value:String(repeating:"a",count:43))
                ]
                if microsoft { url.queryItems?.append(.init(name:"prompt",value:"select_account")) }
                return profile.updating("flow",flow).updating("authorization",.string(url.string!))
            }
            #expect(input["flow"] == flow && input["port"] == nil)
            if action == "oauthCancel" {
                calls.append("cancel")
                #expect(input["response"] == nil)
                return .object([:])
            }
            #expect(action == "oauthPoll")
            if let target = input["response"]?.stringValue {
                calls.append("submit")
                #expect(target.hasPrefix(path + "?"))
                #expect(!target.contains("127.0.0.1"))
                if mode == .lostReceipt || mode == .unknownResult { throw URLError(.networkConnectionLost) }
                if microsoft {
                    #expect(target.contains("error=access_denied"))
                    return .object(["denied":.bool(true), "entraRefusal":.string(
                        mode == .adminConsent ? "adminConsentRequired" : "organizationPolicy")])
                }
                if mode == .denied {
                    #expect(target.contains("error=access_denied"))
                    return .object(["denied":.bool(true)])
                }
                #expect(target.contains("code=synthetic"))
            } else {
                #expect(input.count == 3)
                if !calls.contains("submit") {
                    if mode == .revoked { calls.append("revoked"); throw ServerError.response(status:403,message:"") }
                    return .object(["pending":.bool(true)])
                }
                calls.append("lookup")
                if mode == .unknownResult { throw URLError(.timedOut) }
            }
            return .object(["connection":connection])
        }
        await client.refresh(force:true)
        let task = Task {
            try await client.signIn(fields,at:1,profile:profile,exchanging:{ progress += 1 },
                                    connected: { results.append($0) }) { url in
                opened += 1
                guard mode != .browserFailed else { return false }
                if mode == .revoked || mode == .cancelled { return true }
                let redirect = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?
                    .first { $0.name == "redirect_uri" }?.value
                guard let redirect, redirect == "http://127.0.0.1:\(port)" + path else { return false }
                let value = mode == .denied || microsoft ? "error=access_denied" : "code=synthetic"
                let issuerField = microsoft ? "" : "&iss=" + issuer
                let target = URL(string:redirect + "?state=" + state + issuerField + "&" + value)!
                returning = Task {
                    let session = URLSession(configuration:.ephemeral)
                    defer { session.invalidateAndCancel() }
                    let result = try? await session.data(from:target)
                    return (result?.1 as? HTTPURLResponse)?.statusCode == 200
                }
                return true
            }
        }
        let timeout = Task {
            try await Task.sleep(for:.seconds(8))
            task.cancel()
        }
        defer { timeout.cancel() }
        if mode == .cancelled {
            for _ in 0..<200 where opened == 0 { try await Task.sleep(for:.milliseconds(10)) }
            task.cancel()
        }
        switch mode {
        case .success, .denied, .lostReceipt:
            let accepted = try await task.value
            #expect(accepted == (mode != .denied))
            #expect(calls == (mode == .lostReceipt ? ["begin","submit","lookup"] : ["begin","submit"]))
        case .adminConsent, .organizationPolicy:
            let refusal: ExternalServiceState = mode == .adminConsent ? .adminConsentRequired : .organizationPolicy
            await #expect(throws: refusal) { try await task.value }
            #expect(calls == ["begin","submit","cancel"])
        case .unknownResult:
            await #expect(throws:ComponentAccountAccess.Failure.unknownResult) { try await task.value }
            #expect(calls == ["begin","submit","lookup","cancel"])
        default:
            await #expect(throws:(any Error).self) { try await task.value }
            #expect(calls == (mode == .revoked ? ["begin","revoked","cancel"] : ["begin","cancel"]))
        }
        if let returning { #expect(await returning.value) }
        let expected = try #require(connection.stringValue.flatMap(UUID.init(uuidString:)))
        #expect(results == (mode == .success || mode == .lostReceipt ? [expected] : []))
        #expect(opened == (mode == .invalidDestination ? 0 : 1))
        #expect(progress == (calls.contains("submit") ? 1 : 0))
        #expect(!client.busy && client.catalog?["response"] == nil)
    }
}

extension ComponentBrowserSignInTests {
    @Test func recoveryRejectsAReceiptForAnotherConnection() async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        let fields: ComponentClient.Payload = ["workspaceID":workspace, "method":.string("oauth"),
            "reauthorizeConnection":.string(UUID().uuidString)]
        var actions = [String]()
        let client = ComponentClient(area: nil) { input in
            let action = input["action"]?.stringValue ?? ""
            actions.append(action)
            switch action {
            case "catalog": return .object(["workspaceID":workspace, "revision":.number(1), "installations":.array([])])
            case "oauthBegin": return .object(["flow":flow, "authorization":.string("https://login.example/start")])
            case "oauthPoll": return .object(["connection":.string(UUID().uuidString)])
            case "oauthCancel": return .object([:])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh(force: true)
        await #expect(throws: ServerError.self) {
            try await client.signIn(fields, at: 1, connected: { _ in Issue.record("Unexpected navigation") }) { _ in true }
        }
        #expect(actions == ["catalog", "oauthBegin", "oauthPoll", "oauthCancel"])
    }

    @Test func hostProbeUsesTheSameCapabilities() async throws {
        let client = ComponentClient(area:nil) { payload in
            #expect(payload["action"] == .string("probeAccount"))
            #expect(payload["hostCapabilities"] == HostCapability.advertisement)
            return .object([:])
        }
        _ = try await client.request("probeAccount")
    }
}

extension ComponentBrowserSignInTests {
    @Test(arguments:[true,false])
    func switchingWorkspacesOnlyCancelsOnTheOriginalHost(duringBegin: Bool) async throws {
        let original = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        var active = true
        var cancels = [ComponentJSON]()
        var opened = false
        let client = ComponentClient(area:nil) { input in
            guard input["action"] == .string("catalog") else {
                Issue.record("An old authorization reached the replacement transport.")
                throw CancellationError()
            }
            return .object(["workspaceID":original,"revision":.number(1),"installations":.array([])])
        }
        await client.refresh(force:true)
        let session = ComponentOAuthSession(current:{ active },begin:{ fields in
            #expect(fields["workspaceID"] == original)
            if duringBegin { active = false }
            return .object(["flow":flow,"authorization":.string("https://login.example/authorize")])
        },cancel:{ cancels.append($0) })
        let fields = ["workspaceID":original,"method":ComponentJSON.string("oauth")]
        await #expect(throws:CancellationError.self) {
            try await client.signIn(fields,at:1,session:session) { _ in
                opened = true
                active = false
                return true
            }
        }
        #expect(opened == !duringBegin)
        #expect(cancels == [flow])
        #expect(!client.busy)
    }
}
