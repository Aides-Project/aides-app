import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct TrustedOAuthTests {
    typealias Catalog = TrustedOAuth.Catalog
    typealias Row = TrustedOAuth.Entry
    typealias Check = TrustedOAuth.Check
    let base = "https://www.googleapis.com/auth/"
    let now = Date(timeIntervalSince1970:1_800_000_000)
    let driveChecks: Set<Check> = [.limitedUse,.driveAPI,.regionalAccess,.adminAccess,.standardTier,.verifiedDeletion]
    let agentChecks: Set<Check> = [.mcpAPI,.agentClient,.regionalAccess,.adminAccess,.standardTier,.verifiedDeletion]
    let gmailID = "101-example.apps.googleusercontent.com"
    let outlookID = "12345678-1234-4321-8abc-aaaaaaaaaaaa"

    private func row(_ service: TrustedOAuth.Service, _ client: String, _ scopes: Set<String>,
                     _ checks: Set<Check>, environment: TrustedOAuth.Environment = .testing,
                     agent: TrustedOAuth.Agent? = nil, github: TrustedOAuth.GitHub? = nil,
                     picker: Bool = false, map: [String:Set<String>] = [:]) -> Row {
        var common: Set<Check> = [.publicClient,.identity,.refresh,.revocation,.distribution]
        if service == .github { common.formUnion([.deviceFlow,.installationSelection]) }
        else { common.insert(.loopbackPKCE) }
        let review = TrustedOAuth.Review(environment:environment,service:service,
            reference:"\(service.rawValue).\(environment.rawValue).1",checks:common.union(checks),scopes:scopes)
        return .init(service:service,registration:.init(review:review,clientID:client,
            agent:agent,github:github,pickerEnabled:picker,remoteScopes:map))
    }

    private func pins(_ names: Set<String>, age: TimeInterval = 1, limit: Int = 32) -> TrustedOAuth.Agent {
        let pins = Dictionary(uniqueKeysWithValues:names.sorted().enumerated().map {
            ($1,String(repeating:String($0,radix:16),count:64))
        })
        return .init(firstObtained:now.addingTimeInterval(-age),pins:pins,
                     dailyLimit:limit,standardTier:true,verifiedDeletion:true)
    }

    @Test func purposeIsolationScopeReductionAndRollback() throws {
        let gmail = row(.gmail,gmailID,["openid",base+"gmail.readonly"],[.limitedUse,.humanOnly])
        let drive = row(.googledrive,"102-abc.apps.googleusercontent.com",
                        ["openid",base+"drive.file"],driveChecks.union([.humanOnly,.picker]),picker:true)
        let sharedProject = row(.googledrive,"101-abc.apps.googleusercontent.com",
                                ["openid",base+"drive.file"],driveChecks.union([.humanOnly]))
        let live = row(.gmail,"103-abc.apps.googleusercontent.com",gmail.registration.scopes,
                       [.limitedUse,.humanOnly],environment:.production)
        let catalog = Catalog(testing:[gmail,drive],production:[live])
        #expect(catalog.valid(now:now))
        let mail = try #require(catalog.registration(.gmail,in:.testing,now:now))
        #expect(mail.permits(client:gmailID,requested:mail.scopes))
        #expect(!mail.permits(client:live.registration.clientID,requested:mail.scopes))
        #expect(!mail.permits(client:gmailID,requested:mail.scopes.union([base+"gmail.send"])))
        #expect(catalog.registration(.gmail,in:.production)?.clientID == live.registration.clientID)
        #expect(catalog.registration(.googledrive,in:.production) == nil)
        #expect(!Catalog(testing:[gmail,gmail],production:[]).valid())
        #expect(!Catalog(testing:[gmail,sharedProject],production:[]).valid())
        #expect(!Catalog(testing:[gmail],production:[gmail]).valid())
        #expect(!Catalog(testing:[.init(service:.gmailagent,registration:mail)],production:[]).valid())
        let cross = row(.gmail,"101-def.apps.googleusercontent.com",mail.scopes,
                        [.limitedUse,.humanOnly],environment:.production)
        #expect(!Catalog(testing:[gmail],production:[cross]).valid())
        let rollback = Catalog(testing:[],production:[])
        #expect(rollback.valid())
        #expect(rollback.registration(.gmail,in:.testing) == nil)
        #expect(rollback.registration(.gmail,in:.production) == nil)
    }

    @Test func googleAgentEvidenceIsTimeLimitedAndIndependent() {
        let drive = row(.googledriveagent,"102-abc.apps.googleusercontent.com",
                        ["openid",base+"drive.file"],driveChecks.union(agentChecks),
                        agent:pins(GoogleDriveAgentReview.tools))
        func gmail(_ agent: TrustedOAuth.Agent) -> Row {
            row(.gmailagent,gmailID,["openid",base+"gmail.messages.readonly"],
                agentChecks.union([.limitedUse]),agent:agent)
        }
        let mail = gmail(pins(GmailAgentReview.tools,age:2))
        let catalog = Catalog(testing:[drive,mail],production:[])
        #expect(catalog.valid(now:now))
        let deadline = now.addingTimeInterval(30*86400-2)
        #expect(catalog.registration(.gmailagent,in:.testing,now:deadline) == nil)
        #expect(catalog.registration(.googledriveagent,in:.testing,now:deadline) != nil)
        for invalid in [pins(GmailAgentReview.tools,age:-1),pins(GmailAgentReview.tools,limit:5001),
                        pins(GoogleDriveAgentReview.tools),pins(GmailAgentReview.tools.subtracting(["reply"]))] {
            #expect(!gmail(invalid).registration.valid(now:now))
        }
        #expect(!row(.gmail,gmailID,mail.registration.scopes,[.limitedUse,.humanOnly]).registration.valid(now:now))
        #expect(!row(.gmail,gmailID,["openid",base+"gmail.readonly"],[.humanOnly]).registration.valid(now:now))
    }

    @Test func delegatedClientsAndRemoteMappingsAreClosed() {
        let required: Set<String> = ["openid","offline_access","User.Read"]
        let mail = row(.outlook,outlookID,required.union(["Mail.ReadBasic"]),[.delegated])
        let drive = row(.onedrive,outlookID,required.union(["Files.Read"]),[.delegated])
        #expect(mail.registration.valid(now:now) && drive.registration.valid(now:now))
        #expect(!Catalog(testing:[mail,drive],production:[]).valid())
        #expect(!row(.outlook,outlookID,drive.registration.scopes,[.delegated]).registration.valid(now:now))
        #expect(!row(.onedrive,outlookID,required.union(["Files.Read.All"]),[.delegated]).registration.valid(now:now))
        let cfID = String(repeating:"a",count:32)
        let cf = row(.cloudflare,cfID,["offline_access","account-settings.read","zone.read"],[.scopeMapping],
                     map:["account.read":["account-settings.read"],"zone.read":["zone.read"]])
        #expect(cf.registration.valid(now:now))
        let dns = row(.cloudflare,cfID,cf.registration.scopes.union(["dns.read"]),[.scopeMapping],
                      map:["account.read":["account-settings.read"],"zone.read":["zone.read"],"dns.read":["dns.read"]])
        #expect(dns.registration.valid(now:now))
        let wrong = row(.cloudflare,cfID,["offline_access","account.read","zone.read"],[.scopeMapping],
                        map:["account.read":["account.read"],"zone.read":["zone.read"]])
        #expect(!wrong.registration.valid(now:now))
        var mismatch = cf.registration
        mismatch.remoteScopes["zone.read"] = ["dns.write"]
        #expect(!mismatch.valid(now:now))
        let vercel = row(.vercel,"cl_"+cfID,["openid","offline_access"],[.scopeMapping,.apiPermissions],
                         map:["project.read":["Team:Read Only","Projects:Read Only"]])
        #expect(vercel.registration.valid(now:now))
        var write = vercel.registration
        write.remoteScopes["project.read"] = ["Projects:Read Write"]
        #expect(!write.valid(now:now))
    }

    @Test func githubAppRequiresReviewedMinimumPermissions() {
        func app(_ checks: String) -> TrustedOAuth.GitHub {
            .init(appID:1234,slug:"fixture-app",owner:"example",name:"Fixture App",
                  permissions:["metadata":"read","pull_requests":"read","checks":checks])
        }
        let client = "Iv23"+String(repeating:"a",count:16)
        let good = row(.github,client,["offline_access"],[],github:app("read"))
        #expect(good.registration.valid(now:now))
        #expect(!row(.github,client,["repo"],[],github:app("read")).registration.valid(now:now))
        #expect(!row(.github,client,["offline_access"],[],github:app("write")).registration.valid(now:now))
        #expect(!row(.github,"https://invalid.example",["offline_access"],[],github:app("read")).registration.valid(now:now))
        #expect(!row(.github,client,["offline_access"],[]).registration.valid(now:now))
    }

    #if DEBUG && !AIDES_OAUTH_TESTING
    @Test func identicalRemoteScopesCannotMoveBetweenAccountsOrLocalPermissions() async throws {
        let provider = try GmailOAuth.profile(gmailID)
        let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
        defer { callback.close() }
        let fields: [String:CJ] = [
            "id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),
            "owner":.id(UUID()),"installation":.id(UUID()),"entry":.string("gmail"),
            "declaration":.string("gmail"),"origin":.string(GmailOAuth.origin),
            "name":.string("Synthetic"),"subject":.string("oauth"),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])
        ]
        let account = try HostAccount.decode(.object(fields))
        let transport = ServiceTransport(loopbackTestAnchor:Data(),port:0)
        let (_, registration) = try await provider.begin(account,callback:callback,transport:transport)
        let secret = try HostAccountSecret(access:"synthetic",oauth:registration)
        #expect(provider.accepts(secret,for:account))
        for key in ["generation","workspace","installation","owner","permissions","entry"] {
            var other = fields
            switch key {
            case "permissions": other[key] = .array([.string("mail.body")])
            case "entry": other[key] = .string("gmailagent")
            default: other[key] = .id(UUID())
            }
            let substituted = try HostAccount.decode(.object(other))
            #expect(!provider.accepts(secret,for:substituted))
            #expect(await provider.withdraw(secret,for:substituted,transport:transport) == "unconfirmed")
        }
    }
    #endif
}

#if DEBUG && !AIDES_RELEASE_BUILD
extension TrustedOAuthTests {
    @Test func testClientsAreReservationsNotApprovals() throws {
        let clients = TrustedOAuth.TestClient.reserved
        #expect(clients.count == 6 && Set(clients.map(\.clientID)).count == 6)
        #expect(Set(clients.compactMap(\.googleProject)) == ["701536319955","656960311391","698527671404","654180342696"])
        #expect(Set(clients.map(\.service)) == [.gmail,.gmailagent,.googledrive,.googledriveagent,.outlook,.onedrive])
        for client in clients {
            let service = client.service
            let selected = client.local
            let remote: Set<String>
            switch service {
            case .gmail: remote = try GmailOAuth.requested(selected)
            case .gmailagent: remote = try GmailAgentOAuth.requested(selected)
            case .googledrive,.googledriveagent:
                let purpose = try #require(GoogleDrivePurpose(rawValue:service.rawValue))
                #expect(selected == purpose.required)
                remote = Set(GoogleDrivePurpose.providerScopes)
            case .outlook: remote = try OutlookOAuth.requested(selected)
            case .onedrive: remote = try OneDriveOAuth.requested(selected)
            default: Issue.record("Unexpected reservation"); continue
            }
            #expect(remote == client.external)
            #expect(TrustedOAuth.registration(service) == nil)
            #expect(!OAuthProvider.installed.contains { $0.id == service.rawValue })
            // No review or Agent evidence is synthesized for any real ID.
            let pending = TrustedOAuth.Registration(review:.init(environment:.testing,service:service,
                reference:"",checks:[],scopes:remote),clientID:client.clientID)
            #expect(TrustedOAuth.TestClient.allows(pending))
            #expect(!pending.valid(now:now))
            for environment in [TrustedOAuth.Environment.testing,.production] {
                let other = service == .gmail ? TrustedOAuth.Service.gmailagent : .gmail
                for (slot,id,scopes) in [(service,client.clientID,remote),(other,client.clientID,remote),
                                         (service,client.clientID,remote.union(["mail.send"]))] {
                    let record = TrustedOAuth.Registration(review:.init(environment:environment,service:slot,
                        reference:"",checks:[],scopes:scopes),clientID:id)
                    #expect(TrustedOAuth.TestClient.allows(record) ==
                            (environment == .testing && service == slot && scopes == remote))
                }
            }
            if let project = client.googleProject {
                let sibling = TrustedOAuth.Registration(review:pending.review,
                    clientID:String(project) + "-other.apps.googleusercontent.com")
                #expect(!TrustedOAuth.TestClient.allows(sibling))
            }
        }
    }
}
#endif
