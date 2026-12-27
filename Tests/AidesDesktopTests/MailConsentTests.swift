import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct MailConsentTests {
    private func list(_ values: [String]) -> ComponentJSON { .array(values.map(ComponentJSON.string)) }

    private func choice(_ route: MailConsent) -> ComponentJSON {
        .object(["id":.string(route.rawValue),"origin":.string(route.origin)])
    }

    private func profile(_ route: MailConsent, scopes: [String]? = nil, graph: [String]? = nil) -> ComponentJSON {
        let endpoint: String
        switch route {
        case .gmail, .gmailagent: endpoint = "https://accounts.google.com/o/oauth2/v2/auth"
        case .fastmail: endpoint = route.origin + "/oauth/authorize"
        case .outlook: endpoint = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
        }
        var value = choice(route).updating("declaration",.string(route.rawValue))
            .updating("authorizationURL",.string(endpoint)).updating("verifiesIdentity",.bool(true))
            .updating("callbackPath",.string("/oauth/" + route.rawValue))
            .updating("scopes",list(scopes ?? route.scopes))
        if route != .outlook { value = value.updating("issuer",.string(route.google ? "https://accounts.google.com" : route.origin)) }
        if let graph { value = value.updating("externalScopes",list(graph)) }
        return value
    }

    private func connector(_ route: MailConsent) -> ComponentJSON {
        let rows = [("inbox","read"),("open","read"),("draft","create"),("send","send"),("find","read"),("change","update")]
        let operations: [ComponentJSON] = rows.map { op, action in
            let agent = route == .gmailagent || op == "find"
            return .object(["id":.string(op),"connection":.string(route.rawValue),"availability":list([agent ? "agent" : "view"]),
                "effects":list([action == "send" ? "create" : action,"outbound"]),
                "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                    "action":.string(action),"profile":.object(["id":.string(route.rawValue)])])])
        }
        return .object(["connections":.array([choice(route)]),"operations":.array(operations)])
    }

    @Test(arguments: MailConsent.allCases)
    func onlyMatchingHostAndInstalledRoutes(_ route: MailConsent) {
        let connector = connector(route)
        let profile = profile(route)
        let offered = route.offered(profile,connector:connector)
        #expect(offered.contains("mail.list"))
        #expect(!offered.contains("mail.sync"))
        #expect(!offered.contains("mail.trash"))
        #expect(offered.contains("mail.cloud") == !route.google)
        for (key,value) in [("id","other"),("origin","https://other.test"),("issuer","https://other.test"),
                            ("authorizationURL","https://other.test/signin"),("callbackPath","/oauth/another")] {
            #expect(route.offered(profile.updating(key,.string(value)),connector:connector).isEmpty)
        }
        #expect(route.offered(profile.updating("verifiesIdentity",.bool(false)),connector:connector).isEmpty)
        #expect(route.offered(profile.updating("scopes",list(["mail.list","mail.list"])),connector:connector).isEmpty)
        #expect(route.offered(profile,connector:connector.updating("connections",.array([choice(route),choice(route)]))).isEmpty)
        let access = ComponentAccountAccess(pairedCallbacks:true,profiles:[profile],availability:"missingReview")
        #expect(access.profile(entry:route.rawValue,choice:choice(route),standard:false) == nil)
        let old = choice(route).updating("entry",.string(route.rawValue)).updating("declaration",.string(route.rawValue))
            .updating("method",.string("oauth")).updating("id",.string("synthetic")).updating("scopes",list(["mail.cloud"]))
        let disconnected = ComponentJSON.object(["local":.string("disconnected"),"provider":.string("unsupported")])
        #expect(MailDisconnectReceipt(account:old,result:disconnected)?.links.isEmpty == false)
    }

    @Test func googlePurposesAreIndependentEvenWhenHostAdvertisesLegacyScopes() {
        for route in [MailConsent.gmail,.gmailagent] {
            let host = profile(route,scopes:route.scopes + ["mail.cloud","mail.sync"])
            let offered = route.offered(host,connector:connector(route))
            #expect(!offered.contains("mail.cloud") && !offered.contains("mail.sync"))
            let minimal = route == .gmail ? ["mail.list"] : ["mail.agent","mail.list","mail.local"]
            #expect(route.valid(minimal,profile:host))
            #expect(!route.valid(minimal + ["mail.cloud"],profile:host))
            #expect(!route.valid(minimal + ["mail.send"],profile:host))
            #expect(route.valid(minimal + ["mail.draft","mail.send"],profile:host))
            let other = route == .gmail ? MailConsent.gmailagent : .gmail
            #expect(route.offered(profile(other),connector:connector(route)).isEmpty)
            #expect(route.offered(host,connector:connector(other)).isEmpty)
            #expect(!route.valid(minimal + ["mail.draft"],profile:profile(route,scopes:minimal)))
            #expect(route.requested(Set(minimal)) == ["openid","https://www.googleapis.com/auth/" +
                (route == .gmail ? "gmail.readonly" : "gmail.messages.readonly")])
        }
        #expect(!MailConsent.gmail.valid(["mail.list","mail.agent","mail.local"]))
        #expect(!MailConsent.gmailagent.valid(["mail.agent","mail.list"]))
        #expect(!MailConsent.gmailagent.valid(["mail.agent","mail.list","mail.cloud"]))
    }

    @Test func graphApprovalIsAnExactTierAndSendIsIndependent() {
        let route = MailConsent.outlook
        let connector = connector(route)
        let base = ["openid","User.Read","offline_access"]
        let read = profile(route,graph:base + ["Mail.Read"])
        let basic = profile(route,graph:base + ["Mail.ReadBasic"])
        let write = profile(route,graph:base + ["Mail.ReadWrite"])
        let send = profile(route,graph:base + ["Mail.ReadWrite","Mail.Send"])
        #expect(route.offered(profile(route,graph:[]),connector:connector).isEmpty)
        #expect(route.offered(profile(route,graph:["Mail.ReadBasic"]),connector:connector).isEmpty)
        #expect(!route.offered(basic,connector:connector).contains("mail.body"))
        #expect(!route.offered(read,connector:connector).contains("mail.draft"))
        #expect(!route.offered(write,connector:connector).contains("mail.send"))
        #expect(route.offered(send,connector:connector).contains("mail.send"))
        #expect(route.valid(["mail.list"],profile:basic))
        #expect(!route.valid(["mail.list"],profile:read))
        #expect(route.valid(["mail.list","mail.body"],profile:read))
        #expect(!route.valid(["mail.body"],profile:write))
        #expect(route.valid(["mail.draft"],profile:write))
        #expect(!route.valid(["mail.draft","mail.send"],profile:write))
        #expect(!route.valid(["mail.send"],profile:send))
        #expect(route.valid(["mail.draft","mail.send"],profile:send))
        #expect(route.requested(["mail.list","mail.body","mail.draft","mail.send"]) == Set(base + ["Mail.ReadWrite","Mail.Send"]))
        #expect(route.valid(["mail.list"],profile:profile(route)))
    }

    @Test func outlookPinsReviewedMailGrantsAndInteractiveAccountSelection() throws {
        let route = MailConsent.outlook
        let scopes = ["openid","User.Read","offline_access","Mail.ReadBasic"]
        let reviewed = profile(route,graph:scopes)
        let fields = ComponentJSON.object(["scopes":list(["mail.list"]),"entry":.string("outlook")])
        for extra in ["Files.Read","Mail.ReadBasic","Mail.Read.Shared","Mail.ReadWrite.All"] {
            let invalid = profile(route,graph:scopes + [extra])
            #expect(route.offered(invalid,connector:connector(route)).isEmpty)
            #expect(!route.valid(["mail.list"],profile:invalid))
        }
        var endpoint = try #require(URLComponents(string:reviewed.text("authorizationURL")))
        endpoint.queryItems = [.init(name:"scope",value:scopes.joined(separator:" ")),
                               .init(name:"code_challenge_method",value:"S256")]
        for prompt in ["none","consent","select_account"] {
            var request = endpoint
            request.queryItems?.append(.init(name:"prompt",value:prompt))
            let url = try #require(request.url)
            #expect(route.verifies(url,profile:reviewed,response:reviewed,fields:fields) == (prompt == "select_account"))
            for changed in [profile(route),profile(route,graph:scopes + ["Mail.Read"]),
                            reviewed.updating("id",.string("onedrive"))] {
                #expect(!route.verifies(url,profile:reviewed,response:changed,fields:fields))
            }
        }
    }

    @Test(arguments: MailConsent.allCases)
    func exactBrowserScopeAndDowngrade(_ route: MailConsent) throws {
        let selected = route == .gmailagent ? ["mail.agent","mail.list","mail.local"] : ["mail.list"]
        let host = profile(route)
        let fields = ComponentJSON.object(["scopes":list(selected),"entry":.string(route.rawValue)])
        let approved = route.requested(Set(selected)).sorted().joined(separator:" ")
        var endpoint = try #require(URLComponents(string:host.text("authorizationURL")))
        endpoint.queryItems = [.init(name:"scope",value:approved),.init(name:"code_challenge_method",value:"S256"),
                               .init(name:"include_granted_scopes",value:"false"),.init(name:"access_type",value:"offline")]
        if route == .outlook { endpoint.queryItems?.append(.init(name:"prompt",value:"select_account")) }
        let url = try #require(endpoint.url)
        #expect(route.verifies(url,profile:host,response:host,fields:fields))
        if route.google {
            let limited = profile(route,scopes:selected,graph:route.requested(Set(selected)).sorted())
            #expect(route.verifies(url,profile:limited,response:limited,fields:fields))
            #expect(!route.verifies(url,profile:limited,response:host,fields:fields))
            let wrong = limited.updating("externalScopes",list(["openid","https://www.googleapis.com/auth/gmail.modify"]))
            #expect(!route.verifies(url,profile:limited,response:wrong,fields:fields))
            #expect(!route.valid(selected + ["mail.body"],profile:limited))
        }
        // Fastmail uses the same JMAP grant for reading and draft storage.
        // Adding submission changes the provider request on all four routes.
        let broader = fields.updating("scopes",list(selected + ["mail.draft","mail.send"]))
        #expect(!route.verifies(url,profile:host,response:host,fields:broader))
        endpoint.queryItems?.append(.init(name:"scope",value:approved))
        let duplicate = try #require(endpoint.url)
        #expect(!route.verifies(duplicate,profile:host,response:host,fields:fields))
        if route == .fastmail {
            #expect(!approved.contains("submission"))
            #expect(route.requested(["mail.draft","mail.send"]).contains("urn:ietf:params:jmap:submission"))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAIL_CONNECTORS"] != nil))
    func currentEmailPackage() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_MAIL_CONNECTORS"])
        for route in MailConsent.allCases {
            let path = URL(filePath:folder).appending(path:route.rawValue + ".json")
            let connector = try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:path))
            #expect(route.offered(profile(route),connector:connector) == route.scopes)
            if route == .gmail {
                let row = profile(route).updating("method",.string("oauth")).updating("entry",.string("gmail"))
                let allowed = route.humanOperations(connector,account:row)
                #expect(allowed == Set(connector.items("operations").map(\.fieldID)))
                let listOnly = row.updating("scopes",list(["mail.list"]))
                #expect(route.humanOperations(connector,account:listOnly) == ["status","inbox","folders","thread","history"])
                let wrong = row.updating("scopes",list(["mail.list","mail.agent"]))
                #expect(route.humanOperations(connector,account:wrong).isEmpty)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAIL_CONNECTORS"] != nil))
    func fastmailAliasRequiresTheSameVerifiedIdentityAtSend() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_MAIL_CONNECTORS"])
        let path = URL(filePath:folder,directoryHint:.isDirectory).deletingLastPathComponent()
            .appending(path:"views/fastmail.json")
        let view = try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:path))
        let editor = try #require(try PresentationEditor(view))
        let send = try #require(view.items("actions").first { $0.fieldID == "send" })
        let initial = try #require(view["state"])
        let primary = ComponentJSON.object(["identity":.string("primary"),"from":.string("one@example.test")])
        let alias = ComponentJSON.object(["identity":.string("alias"),"from":.string("two@example.test")])
        let verified = ["identities":ComponentJSON.array([primary,alias])]
        let selected = editor.edit(initial.updating("identity",.string("alias")),after:initial,data:verified)
        #expect(selected.text("from") == "two@example.test")
        #expect(editor.matchesSelection(send,state:selected,data:verified))
        #expect(!editor.matchesSelection(send,state:selected,data:["identities":.array([primary])]))
        #expect(!editor.matchesSelection(send,state:selected,data:["identities":.array([alias,alias])]))
        #expect(!editor.matchesSelection(send,state:selected.updating("from",primary["from"]),data:verified))
    }

    @Test func onlyGmailSkillsAndActualGmailSelectionsAreLocalOnly() {
        let shared = ComponentJSON.object(["optionalRequires":list(["connector:gmailagent","connector:fastmail"])])
        let dedicated = ComponentJSON.object(["requires":list(["connector:gmailagent"])])
        #expect(MailConsent.localSkill(dedicated,connector:nil))
        #expect(!MailConsent.localSkill(shared,connector:nil))
        for route in MailConsent.allCases {
            let binding = ComponentJSON.object(["entry":.string(route.rawValue)])
            #expect(MailConsent.localSkill(shared,connector:binding) == route.google)
        }
    }

    @Test func googleAndFastmailDescriptionsAreLocalizedWithoutRawScopeNames() {
        let key = "Sign in to the primary Fastmail mailbox. Aliases share its inbox. Choose a verified sender when writing a message."
        #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        let old = MailConsent.gmailagent.summary(["mail.cloud"])
        #expect(!old.contains("mail.cloud"))
        #expect(MailConsent.gmail.title != MailConsent.gmailagent.title)
    }
}
