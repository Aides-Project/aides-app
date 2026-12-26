import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct GitHubSignInTests {
    private let workspace = ComponentJSON.string(UUID().uuidString)
    private let flow = ComponentJSON.string(UUID().uuidString)
    private let identity = UUID()
    private let install = UUID().uuidString
    private var item: ComponentJSON {
        .object(["id":.string(install), "official":.bool(true), "source":.string("github"),
                 "manifest":.object(["id":.string("github")]), "connectors":.object([
                    "repository":.object(["connections":.array([.object([
                        "id":.string("account"),"origin":.string(GitHubSignIn.origin)])])])])])
    }
    private var profile: ComponentJSON {
        .object(["id":.string("githubapp"),"declaration":.string("account"),"origin":.string(GitHubSignIn.origin),
            "appID":.number(3),"appOwner":.string("example"),"appSlug":.string("sample-app"),"appName":.string("Sample App"),
            "authorizationURL":.string("https://github.com/login/device"),"deviceFlow":.bool(true),"verifiesIdentity":.bool(true),
            "identities":.array([.object(["id":.string(identity.uuidString),"name":.string("Sample")])]),
            "semanticDigest":.string(String(repeating:"a",count:64)),
            "scopes":.array(GitHubSignIn.permissions.map(ComponentJSON.string))])
    }
    private var reply: ComponentJSON {
        profile.updating("flow",flow).updating("expiresIn",.number(30))
            .updating("userCode",.string(Array(repeating:String(repeating:"Q",count:4),count:2).joined(separator:"-")))
    }
    private func service(_ profile: ComponentJSON, status: String = "available") -> GitHubSignIn? {
        GitHubSignIn(item:item,access:.init(pairedCallbacks:true,profiles:[profile],availability:status))
    }
    private var request: GitHubSignIn.Request? {
        service(profile)?.request(name:"Sample",scopes:["checks.read"],identity:.existing(identity),recovery:nil,
                                  installation:install,workspace:workspace)
    }
    private var catalog: ComponentJSON {
        .object(["workspaceID":workspace,"revision":.number(5),"installations":.array([item])])
    }

    @Test func trustedConfigurationAndSeparateLegacyTokenPath() throws {
        let config = try #require(service(profile))
        let other = ComponentJSON.object(["id":.string("other")])
        #expect(GitHubSignIn(item:item,access:.init(pairedCallbacks:true,profiles:[other,profile],availability:"available")) != nil)
        #expect(GitHubSignIn(item:item,access:.init(pairedCallbacks:true,profiles:[profile,profile],availability:"available")) == nil)
        #expect(service(profile,status:"missingReview") == nil)
        #expect(service(profile,status:"untrustedComponent") == nil)
        #expect(GitHubSignIn(item:item.updating("official",.bool(false)),access:
            .init(pairedCallbacks:true,profiles:[profile],availability:"available")) == nil)
        #expect(GitHubSignIn(item:item,access:.init(pairedCallbacks:false,profiles:[profile],availability:"available")) == nil)
        for (key,value) in ["appSlug":"../attacker","authorizationURL":"https://github.com/login/device?code=other",
                            "origin":"https://api.github.com.example","semanticDigest":"unapproved","appName":"\u{202E}spoof"] {
            #expect(service(profile.updating(key,.string(value))) == nil)
        }
        let token = try #require(GitHubSignIn.tokenRequest(name:"Separate",token:"synthetic",item:item,workspace:workspace))
        #expect(Set(token.keys) == ["name","origin","workspaceID","installation","entry","secret"])
        #expect(GitHubSignIn.tokenRequest(name:"Separate",token:"bad\nvalue",item:item,workspace:workspace) == nil)
        let payload = try #require(request?.fields)
        #expect(payload["identity"] == .string(identity.uuidString))
        #expect(payload["subject"] == .string("oauth"))
        #expect(payload["scopes"] == .array([.string("checks.read")]))
        for key in ["secret","response","userCode","deviceCode","port","endpoint","authorization"] {
            #expect(payload[key] == nil)
        }
        for target: ComponentSignInIdentity.Target in [.undecided,.existing(UUID())] {
            #expect(config.request(name:"Sample",scopes:["pulls.read"],identity:target,recovery:nil,
                                   installation:install,workspace:workspace) == nil)
        }
        #expect(config.request(name:"Sample",scopes:["repo"],identity:.another,recovery:nil,
                               installation:install,workspace:workspace) == nil)
        let recovery = UUID()
        let renewal = try #require(config.request(name:"Sample",scopes:["pulls.read"],identity:.undecided,
                                                  recovery:recovery,installation:install,workspace:workspace))
        #expect(renewal.fields["reauthorizeConnection"] == .string(recovery.uuidString))
        #expect(renewal.fields["identity"] == nil)
    }

    @Test func challengePinsAndLifetime() throws {
        let config = try #require(service(profile))
        for key in ["origin","declaration","appID","appName","appSlug","appOwner","semanticDigest","deviceFlow",
                    "authorizationURL","userCode","expiresIn","deviceCode","authorization"] {
            let changed = reply.updating(key,.string("unexpected"))
            #expect(throws:GitHubSignIn.Failure.invalid) {
                _ = try GitHubSignIn.Challenge(reply:changed,service:config,started:.now,current:{ true })
            }
        }
        let challenge = try GitHubSignIn.Challenge(reply:reply,service:config,started:.now,current:{ false })
        #expect(challenge.visibleCode == nil)
        let old = ContinuousClock.now - .seconds(31)
        #expect(throws:GitHubSignIn.Failure.expired) {
            _ = try GitHubSignIn.Challenge(reply:reply,service:config,started:old,current:{ true })
        }
    }

    @Test(arguments:["success","denied","expired","rateLimited","disabled","mismatch","lost","switched","invalid"])
    func onlyTheInitiatorSeesTheChallenge(_ mode: String) async throws {
        let request = try #require(request)
        let connection = UUID()
        var polls = 0, cancels = 0, presentations = 0
        var visible = false, active = true
        let client = ComponentClient(area:nil) { fields in
            if fields["action"] == .string("catalog") { return catalog }
            #expect(Set(fields.keys) == ["action","flow","workspaceID"])
            #expect(fields["action"] == .string("oauthPoll"))
            #expect(fields["flow"] == flow && fields["workspaceID"] == workspace)
            polls += 1
            if polls == 1 { return .object(["pending":.bool(true)]) }
            switch mode {
            case "lost": throw ServerError.invalidResponse
            case "mismatch": return .object(["denied":.bool(true),"identityMismatch":.bool(true)])
            case "success": return .object(["connection":.string(connection.uuidString)])
            default: return .object(["failure":.string(mode)])
            }
        }
        await client.refresh()
        let session = ComponentOAuthSession(current:{ active },begin:{ fields in
            #expect(fields["revision"] == .number(5))
            #expect(fields["deviceFlow"] == .bool(true))
            if mode == "switched" { active = false }
            return mode == "invalid" ? reply.updating("appID",.number(1)) : reply
        },cancel:{ value in
            #expect(value == flow)
            #expect(!visible)
            cancels += 1
        })
        do {
            let result = try await GitHubSignIn.authorize(request,client:client,session:session,revision:5,present:{ challenge in
                visible = challenge?.visibleCode != nil
                if visible { presentations += 1 }
            },interval:.milliseconds(1))
            #expect(mode == "success")
            #expect(result == connection)
        } catch is CancellationError { #expect(mode == "switched") }
        catch is ComponentSignInIdentity.Mismatch { #expect(mode == "mismatch") }
        catch ComponentAccountAccess.Failure.unknownResult { #expect(mode == "lost") }
        catch let problem as GitHubSignIn.Failure { #expect(problem.rawValue == mode) }
        #expect(!visible)
        #expect(cancels == (mode == "success" ? 0 : 1))
        #expect(presentations == (["switched","invalid"].contains(mode) ? 0 : 1))
        #expect(polls == (presentations == 0 ? 0 : 2))
    }

    @Test func cancellationDuringBeginCleansUpWithoutDisplayingACode() async throws {
        let client = ComponentClient(area:nil) { _ in catalog }
        await client.refresh()
        let request = try #require(request)
        var cancelled = false
        var resume: CheckedContinuation<ComponentJSON,Never>?
        let session = ComponentOAuthSession(current:{ true },begin:{ _ in
            await withCheckedContinuation { resume = $0 }
        },cancel:{ value in cancelled = value == flow })
        let task = Task {
            try await client.signInToGitHub(request,at:5,session:session) { _ in Issue.record("Closed window") }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while resume == nil && .now < deadline { await Task.yield() }
        try #require(resume != nil)
        #expect(client.busy)
        task.cancel()
        resume?.resume(returning:reply)
        await #expect(throws:CancellationError.self) { try await task.value }
        #expect(cancelled && !client.busy)
    }
}
