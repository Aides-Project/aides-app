import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct VercelAccessTests {
    let installation = UUID().uuidString
    let connection = UUID().uuidString
    var scopes: [String] { ["project.read","domains.read","deployments.read","events.read"] }
    var choice: ComponentJSON { .object(["id":.string("vercel"),"origin":.string("https://api.vercel.com")]) }
    var connector: ComponentJSON {
        let operations = ["project","domains","deployments","events","refresh","other"].map { name in
            ComponentJSON.object(["id":.string(name),"connection":.string("vercel"),
                "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                    "action":.string("read"),"profile":.object(["id":.string("vercel")])]),
                "availability":.array([.string(name == "refresh" ? "automation" : "view")])])
        }
        return .object(["operations":.array(operations),"connections":.array([choice])])
    }
    var item: ComponentJSON {
        .object(["id":.string(installation),"source":.string("github"),"official":.bool(true),
            "manifest":.object(["id":.string("vercel")]), "connectors":.object(["vercel":connector])])
    }
    var profile: ComponentJSON {
        choice.updating("declaration",.string("vercel")).updating("verifiesIdentity",.bool(true))
            .updating("callbackPath",.string("/oauth/vercel"))
            .updating("authorizationURL",.string("https://vercel.com/oauth/authorize"))
            .updating("scopes",.array(scopes.map(ComponentJSON.string)))
    }

    @Test func requiresApprovedInstallationAndRunnableReadOperations() {
        func offered(_ rows: [ComponentJSON], status: String? = "available",
                     paired: Bool = true, installation: ComponentJSON? = nil) -> [String] {
            let access = ComponentAccountAccess(pairedCallbacks:paired,profiles:rows,availability:status)
            return VercelAccess.offered(VercelAccess.profile(access,item:installation ?? item),connector:connector)
        }
        #expect(offered([profile]) == scopes)
        for status in [nil,"missingReview","untrustedComponent","offline"] {
            #expect(offered([profile],status:status).isEmpty)
        }
        #expect(offered([]).isEmpty)
        #expect(offered([profile,profile]).isEmpty)
        #expect(offered([profile],paired:false).isEmpty)
        #expect(offered([profile],installation:item.updating("official",.bool(false))).isEmpty)
        for invalid in [profile.updating("callbackPath",.string("/oauth/other")),
                        profile.updating("authorizationURL",.string("https://example.test/oauth")),
                        profile.updating("verifiesIdentity",.bool(false)),profile.updating("standard",.bool(true)),
                        profile.updating("origin",.string("https://example.test"))] {
            #expect(offered([invalid]).isEmpty)
        }
        let project = connector.updating("operations",.array(Array(connector.items("operations").prefix(1))))
        #expect(VercelAccess.offered(profile,connector:project) == ["project.read"])
        for invalid in [["domains.read"],["project.read","events.read"],["project.read","write"],
                        ["project.read","project.read"]] {
            #expect(offered([profile.updating("scopes",.array(invalid.map(ComponentJSON.string)))]).isEmpty)
        }
    }

    @Test func noManualSecretsOrSubjectAndNoScopeEscalation() throws {
        var draft = ComponentAccountDraft(name:"Sample",declaration:"vercel",method:"oauth",scopeText:"project.read")
        func payload(verified: Bool = true, allowed: [String]? = nil) -> [String:ComponentJSON]? {
            draft.fields(installation:installation,entry:"vercel",choices:[choice],replacing:nil,
                         allowedOAuthScopes:allowed ?? scopes,verifiesIdentity:verified)
        }
        let result = try #require(payload())
        #expect(result["subject"] == .string("oauth") && result["secret"] == nil)
        #expect(payload(verified:false) == nil)
        draft.subject = "person"
        #expect(payload() == nil)
        draft.subject = ""
        for value in ["events.read, project.read","domains.read","project.read,write"] {
            draft.scopeText = value
            #expect(payload() == nil)
        }
        draft.scopeText = scopes.joined(separator:", ")
        #expect(payload() != nil)
        #expect(payload(allowed:["project.read"]) == nil)
        for method in ["token","appPassword"] {
            draft.method = method
            #expect(payload() == nil)
        }
    }

    @Test func browserUsesIdentityScopesOnly() throws {
        var url = try #require(URLComponents(string:profile.text("authorizationURL")))
        let parameters = ["client_id":"cl_" + String(repeating:"A",count:32),"state":String(repeating:"s",count:64),
            "scope":"offline_access openid","response_type":"code","prompt":"consent",
            "redirect_uri":"http://127.0.0.1:42231/oauth/vercel","code_challenge_method":"S256",
            "code_challenge":String(repeating:"r",count:43)]
        func authorize(_ params: [String:String], duplicate: Bool = false) throws -> URL {
            url.queryItems = params.map { URLQueryItem(name:$0.key,value:$0.value) }
            if duplicate { url.queryItems?.append(URLQueryItem(name:"scope",value:"openid")) }
            let response = profile.updating("authorization",.string(try #require(url.string)))
            return try ComponentAccountAccess.verifiedAuthorization(response,profile:profile)
        }
        let result = try authorize(parameters)
        #expect(result.host == "vercel.com")
        for key in ["scope","client_id","prompt","code_challenge_method","extra"] {
            var changed = parameters
            changed[key] = "unexpected"
            #expect(throws:ComponentAccountAccess.Failure.self) { try authorize(changed) }
        }
        #expect(throws:ComponentAccountAccess.Failure.self) { try authorize(parameters,duplicate:true) }
    }
}

extension VercelAccessTests {
    private var account: ComponentJSON {
        .object(["id":.string(connection),"entry":.string("vercel"),"installation":.string(installation),
            "method":.string("oauth"),"declaration":.string("vercel"),"origin":.string(VercelAccess.origin),
            "scopes":.array(scopes.map(ComponentJSON.string))])
    }

    private var binding: ComponentJSON {
        .object(["kind":.string("connector"),"entry":.string("vercel"),"installation":.string(installation),
            "connection":.string(connection),"operations":.array([.string("project")]),
            "resources":.array([.string("team_A/prj_A")])])
    }

    @Test func accountScopeIsSpecificToThisInstalledComponentAndPage() {
        let access = VercelBinding(installation:installation,scopes:Set(scopes))
        #expect(access.accepts(account))
        #expect(access.valid(binding,account:account))
        for change in ["installation","entry","declaration","method","origin","id"] {
            #expect(!access.valid(binding,account:account.updating(change,.string("other"))))
        }
        let limited = VercelBinding(installation:installation,scopes:["project.read"])
        #expect(!limited.accepts(account))
        let basic = account.updating("scopes",.array([.string("project.read")]))
        #expect(limited.permitted(binding,account:basic) == ["project"])
        for operation in ["domains","refresh","unknown","write","deployments","events"] {
            #expect(!access.valid(binding.updating("operations",.array([.string(operation)])),account:basic))
        }
        #expect(access.permitted(binding,account:account) == ["project","deployments","events"])
        #expect(VercelBinding.previewOnly(item,kind:"skill"))
        #expect(VercelBinding.previewOnly(item,kind:"widget"))
        #expect(!VercelBinding.previewOnly(item,kind:"view"))
    }

    @Test func exactDomainRequiresExplicitOperationAndGrant() {
        let access = VercelBinding(installation:installation,scopes:Set(scopes))
        let domain = binding.updating("operations",.array([.string("domains")]))
        #expect(!access.valid(domain,account:account))
        let selected = domain.updating("resources",.array([.string("team_A/prj_A/app.example.test")]))
        #expect(access.valid(selected,account:account))
        #expect(!access.valid(selected.updating("operations",binding["operations"]),account:account))
        #expect(!access.valid(selected,account:account.updating("scopes",.array([.string("project.read")]))))
        for invalid in [["team_A/prj_A/app.test","team_A/prj_B/app.test"],["team_A/prj_A/App.test"],
                        ["team_A/prj_A/*.test"],["team_A/prj_A/app.test."],["team_A/prj_A/https://app.test"],
                        ["team_A/prj_A/app.test:8080"],["team_A/prj_A/app.test/path"],["A/B/app.test"]] {
            #expect(!access.valid(domain.updating("resources",.array(invalid.map(ComponentJSON.string))),account:account))
        }
    }

    @Test func editingTargetsCannotReuseOperationsOrSmuggleDomains() {
        var draft = BindingDraft(existing:binding)
        draft.updateVercelTarget(\.project,to:"prj_B/site.test")
        #expect(draft.value.items("resources").isEmpty && draft.value.items("operations").isEmpty)
        draft.updateVercelTarget(\.project,to:"prj_B")
        draft.updateVercelTarget(\.domain,to:"site.test")
        #expect(draft.value.strings("resources") == ["team_A/prj_B/site.test"])
        draft.updateVercelTarget(\.team,to:"team_B")
        #expect(draft.vercelTarget?.project == "" && draft.vercelTarget?.domain == "")
        draft.updateVercelTarget(\.project,to:"prj_C")
        #expect(draft.value.strings("resources") == ["team_B/prj_C"])
        draft.value = draft.value.updating("operations",binding["operations"]).updating("eligible",.bool(true))
        draft.selectVercelAccount(UUID().uuidString)
        #expect(draft.value.items("resources").isEmpty && draft.value.items("operations").isEmpty)
        #expect(draft.vercelTarget == nil && !draft.value.flag("eligible"))
    }

    @Test func interactivePageShowsOnlyBoundReads() async {
        let area = UUID()
        let source = binding.updating("id",.string("grant")).updating("area",.string(area.uuidString))
            .updating("enabled",.bool(true)).updating("version",.number(2))
        let page = ComponentJSON.object(["id":.string("panel"),"entry":.string("panel"),"kind":.string("view"),
            "installation":.string(installation),"area":.string(area.uuidString),"connector":.string("grant"),
            "enabled":.bool(true),"connectorVersion":.number(2)])
        let widget = page.updating("kind",.string("widget"))
        let stale = page.updating("connectorVersion",.number(1))
        let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([item]),
            "bindings":.array([source,page,widget,stale]),"connections":.array([account])])
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh(force:true)
        #expect(client.vercelOperations(page) == ["project"])
        #expect(client.vercelOperations(stale) == [])
        #expect(client.vercelOperations(widget) == [])
        #expect(client.vercelOperations(page.updating("installation",.string("other"))) == nil)
    }

    @Test func pairedDiscoveryFailsClosedWithoutServiceApproval() async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        var actions = [String]()
        let client = ComponentClient(area:UUID()) { payload in
            let action = payload["action"]?.stringValue ?? ""
            actions.append(action)
            switch action {
            case "catalog":
                return .object(["revision":.number(1),"workspaceID":workspace,"installations":.array([item])])
            case "revision": return .object(["revision":.number(1),"workspaceAccounts":.bool(true)])
            case "oauthProfiles":
                #expect(payload["installation"] == .string(installation) && payload["entry"] == .string("vercel"))
                #expect(payload["workspaceID"] == workspace)
                return .object(["availability":.string("missingReview"),"profiles":.array([profile]),"clientCallback":.bool(true)])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh(force:true)
        let listed = try #require(client.installations.first)
        let request = VercelBinding.Request(epoch:client.epoch,channel:.remote)
        do {
            _ = try await VercelBinding.load(request,client:client,item:listed,revision:1)
            Issue.record("Unexpected approval")
        } catch let error as VercelBinding.Unavailable {
            #expect(error.message == VercelAccess.unavailable("missingReview"))
        }
        #expect(actions == ["catalog","revision","oauthProfiles"])
    }

    @Test func localizedReviewNoticeAndConsent() {
        let key = "Vercel access is off. The workspace host has no approved Vercel API configuration. Signing in alone cannot grant project access."
        #expect(L10n.lookup(key,language:.english) == key)
        #expect(L10n.lookup(key,language:.simplifiedChinese).contains("Vercel API 配置"))
        #expect(L10n.lookup("Exact domain (optional)",language:.simplifiedChinese) == "完整域名（可选）")
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension VercelAccessTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_VERCEL_UI_TEST"] == "1"))
    func nativeReadOnlyForms() async throws {
        let suite = "aides.vercel.native." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:preferences)
        let draft = ComponentAccountDraft(name:"Sample",declaration:"vercel",method:"oauth",scopeText:"project.read")
        for dark in [false,true] {
            local.language = dark ? .simplifiedChinese : .english
            let typography = DesktopTypography(ui:dark ? 19 : 13)
            try await DesktopLocalization.$shared.withValue(local) {
                let root = Form {
                    Section { VercelConsent(scopes:scopes,draft:.constant(draft)) }
                    Section { VercelResourcePicker(draft:.constant(BindingDraft(existing:binding)),account:account) }
                }.formStyle(.desktopSettings).frame(width:500,height:600)
                    .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                    .font(typography.uiFont(.body))
                let host = NSHostingView(rootView:root)
                let window = NSWindow(contentRect:NSRect(x:0,y:0,width:500,height:600),
                                      styleMask:[.titled],backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(100))
                host.layoutSubtreeIfNeeded()
                #expect(!host.subviews.isEmpty && host.fittingSize == NSSize(width:500,height:600))
            }
        }
    }
}
#endif
