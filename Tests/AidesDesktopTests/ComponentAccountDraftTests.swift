import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentAccountDraftTests {
    @Test func explicitHostDeclarationsNeverUseTypedOriginsOrStoreSecrets() throws {
        let main = ComponentJSON.object(["id":.string("service"),"origin":.string("https://service.example")])
        let legacy = ComponentJSON.object(["id":.string("legacy"),"origin":.string("https://api.example")])
        let body = ComponentJSON.object(["connections":.array([main,legacy]),"operations":.array([
            .object(["connection":.string("service"),"execution":.object(["adapter":.string("host")])]),
            .object(["connection":.string("legacy"),"execution":.object(["adapter":.string("http")])])])])
        let choices = ComponentAccountDraft.declarations(body)
        #expect(choices == [main])
        var draft = ComponentAccountDraft()
        draft.origin = "https://untrusted.example"
        draft.name = "Work"
        draft.method = "appPassword"
        draft.scopeText = "list, mail.read"
        draft.subject = "synthetic"
        draft.privateNetwork = true
        func payload() -> [String:ComponentJSON]? {
            draft.fields(installation:"install",entry:"entry",choices:choices,replacing:nil)
        }
        #expect(payload() == nil)
        draft.declaration = "service"
        let fields = try #require(payload())
        #expect(fields["origin"] == main["origin"] && fields["secret"] == nil)
        #expect(fields["privateNetwork"] == nil)
        #expect(fields["scopes"] == .array([.string("list"),.string("mail.read")]))
        draft.endpoint = "imaps://imap.example:993"
        #expect(payload()?["privateNetwork"] == .bool(true))
        draft.scopeText = "list, list"
        #expect(payload() == nil)
        let old = try #require(draft.fields(installation:"install",entry:"entry",choices:[],replacing:nil))
        #expect(Set(old.keys) == ["installation","entry","name","origin"])
    }

    @Test func rotationOnlyNarrowsTheSelectedGrant() {
        let row = ComponentJSON.object(["id":.string("grant"),"installation":.string("install"),"entry":.string("service"),
            "method":.string("token"),"scopes":.array([.string("read"),.string("write")])])
        var draft = ComponentAccountDraft()
        draft.scopeText = "read"
        func fields(_ account:ComponentJSON) -> [String:ComponentJSON]? {
            draft.fields(installation:"install",entry:"service",choices:[],replacing:account)
        }
        #expect(fields(row) == ["connection":.string("grant"),"scopes":.array([.string("read")])])
        #expect(fields(row.updating("installation",.string("fork"))) == nil)
        #expect(fields(row.updating("method",.string("oauth"))) == nil)
        draft.scopeText = "read, delete"
        #expect(fields(row) == nil)
        draft.scopeText = ""
        #expect(fields(row) == nil)
    }

    @Test func oauthRequiresAHostProfileAndNoManualCredential() throws {
        let service = ComponentJSON.object(["id":.string("main"),"origin":.string("https://example.org")])
        var draft = ComponentAccountDraft(name:"Work",declaration:"main",method:"oauth",subject:"tenant-one",scopeText:"list")
        func make(_ scopes: [String]) -> [String:ComponentJSON]? {
            draft.fields(installation:"install",entry:"source",choices:[service],replacing:nil,allowedOAuthScopes:scopes)
        }
        #expect(make([]) == nil)
        #expect(make(["other"]) == nil)
        let fields = try #require(make(["list","details"]))
        #expect(fields["secret"] == nil && fields["endpoint"] == nil && fields["method"] == .string("oauth"))
        draft.endpoint = "https://other.example"
        #expect(make(["list"]) == nil)
        #expect(L10n.lookup("Sign in with browser",language:.simplifiedChinese) == "在浏览器中登录")
    }

    @Test(arguments:ComponentOAuthService.allCases)
    func browserOnlyServicesNeverOfferOrSubmitTypedCredentials(_ service: ComponentOAuthService) throws {
        let name = service.rawValue
        let choice = ComponentJSON.object(["id":.string(name),"origin":.string(service.origin)])
        let scopes: [String] = switch service {
        case .gmailagent: ["mail.agent","mail.list","mail.local"]
        case .googledrive: ["drive.list"]
        case .googledriveagent: ["drive.list","drive.agent","drive.local"]
        case .onedrive: ["drive.read"]
        case .vercel: ["project.read"]
        default: ["mail.list"]
        }
        let subject = service == .onedrive ? UUID().uuidString.lowercased() + ":Example-1" : "test-user"
        let profile = choice.updating("declaration",.string(name)).updating("scopes",.array(scopes.map(ComponentJSON.string)))
        var draft = ComponentAccountDraft()
        #expect(draft.browserRequired(entry:name,choices:[choice]))
        draft.name = "Test"
        draft.declaration = name
        let drive = GoogleDrivePurpose(rawValue:name)
        let verifiesIdentity = drive != nil || service == .vercel
        draft.subject = verifiesIdentity ? "" : subject
        draft.scopeText = scopes.joined(separator:",")
        func submit(_ profiles: [ComponentJSON]) -> [String:ComponentJSON]? {
            let allowed = draft.profileScopes(choices:[choice],profiles:profiles)
            return draft.fields(installation:"item",entry:name,choices:[choice],replacing:nil,allowedOAuthScopes:allowed,verifiesIdentity:verifiesIdentity)
        }
        for method in ["token","appPassword"] {
            draft.method = method
            #expect(submit([]) == nil)
            #expect(submit([profile]) == nil)
            let old = profile.updating("entry",.string(name)).updating("method",.string(method))
                .updating("installation",.string("item"))
            #expect(!old.allowsCredentialReplacement)
            #expect(draft.fields(installation:"item",entry:name,choices:[choice],replacing:old) == nil)
        }
        draft.method = "oauth"
        #expect(submit([]) == nil)
        #expect(submit([profile,profile]) == nil)
        #expect(submit([profile.updating("origin",.string("https://untrusted.example"))]) == nil)
        #expect(submit([profile.updating("declaration",.string("other"))]) == nil)
        let valid = try #require(submit([profile]))
        #expect(valid["method"] == .string("oauth") && valid["secret"] == nil)
        draft.endpoint = "https://untrusted.example"
        #expect(submit([profile]) == nil)
    }

    @Test func reservedOriginsDoNotFallThroughMixedOrLegacyForms() {
        let legacy = ComponentJSON.object(["id":.string("alias"),"origin":.string("https://GMAIL.GOOGLEAPIS.COM.")])
        let cloud = ComponentJSON.object(["id":.string("cloudflare"),"origin":.string("https://api.cloudflare.com")])
        let choices = [legacy,cloud]
        var draft = ComponentAccountDraft(name:"Demo",declaration:"alias",subject:"test",scopeText:"read")
        #expect(draft.browserRequired(entry:"source",choices:choices))
        #expect(draft.fields(installation:"item",entry:"source",choices:choices,replacing:nil) == nil)
        draft.declaration = "cloudflare"
        #expect(!draft.browserRequired(entry:"source",choices:choices))
        #expect(draft.fields(installation:"item",entry:"source",choices:choices,replacing:nil)?["method"] == .string("token"))
        draft.endpoint = "https://gmailmcp.googleapis.com:443/mcp/v1"
        #expect(draft.fields(installation:"item",entry:"source",choices:choices,replacing:nil) == nil)
        draft.origin = ComponentOAuthService.gmail.origin
        #expect(draft.browserRequired(entry:"source",choices:[]))
        #expect(draft.fields(installation:"item",entry:"source",choices:[],replacing:nil) == nil)
        #expect(L10n.lookup("Browser sign-in is unavailable for this service on the host.",language:.simplifiedChinese)
            == "主机暂不支持通过浏览器登录此服务。")
    }

    @Test func browserAndCancel() async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        let payload = ["method":ComponentJSON.string("oauth"),"workspaceID":workspace]
        for mode in ["success","denied","insecure","unavailable"] {
            var actions = [String]()
            let client = ComponentClient(area:nil) { p in
                let action = p["action"]?.stringValue ?? ""
                #expect(p["secret"] == nil)
                if action == "catalog" { return .object(["workspaceID":workspace,"revision":.number(1),"installations":.array([])]) }
                actions.append(action)
                if action == "oauthBegin" {
                    #expect(p["hostCapabilities"] == HostCapability.advertisement)
                    return .object(["flow":flow,"authorization":.string(mode == "insecure" ? "file:///tmp" : "https://origin.test/start")])
                }
                #expect(p == ["action":.string(action),"workspaceID":workspace,"flow":flow])
                return mode == "denied" ? .object(["denied":.bool(true)]) : .object(["connection":.string(UUID().uuidString)])
            }
            await client.refresh(force:true)
            if mode == "insecure" || mode == "unavailable" {
                await #expect(throws:(any Error).self) {
                    try await client.signIn(payload,at:1) { _ in
                        #expect(mode == "unavailable")
                        return false
                    }
                }
                #expect(actions == ["oauthBegin","oauthCancel"])
            } else {
                let result = try await client.signIn(payload,at:1) { $0.absoluteString == "https://origin.test/start" }
                #expect(result == (mode == "success"))
                #expect(actions == ["oauthBegin","oauthPoll"])
            }
            #expect(!client.busy && client.catalog?["authorization"] == nil)
        }
    }

    @Test func accountRequestsNegotiateCapabilitiesAndDoNotCacheSecrets() async throws {
        var actions = [String]()
        let client = ComponentClient(area:nil) { payload in
            if let action = payload["action"]?.stringValue, action != "catalog" {
                actions.append(action)
                #expect(payload["hostCapabilities"] == HostCapability.advertisement)
                #expect(payload["secret"] == .string("test-token"))
                return .object(["connection":.string("grant")])
            }
            #expect(payload["secret"] == nil)
            return .object(["revision":.number(1),"installations":.array([])])
        }
        await client.refresh(force:true)
        for action in ["connect","rotateAccount"] {
            _ = try await client.change(action,["secret":.string("test-token")],at:1)
        }
        #expect(actions == ["connect","rotateAccount"])
        #expect(client.catalog?["secret"] == nil)
        #expect(L10n.lookup("App-specific password",language:.simplifiedChinese) == "App 专用密码")
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ComponentAccountDraftTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ACCOUNT_EVIDENCE"] != nil))
    func nativeAccountForms() async throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_ACCOUNT_EVIDENCE"]))
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "aides.account." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace(preview:true)
        let client = ComponentClient(area:UUID()) { _ in throw ServerError.invalidResponse }
        let entry = ComponentJSON.object(["id":.string("files")])
        let row = ComponentJSON.object(["id":.string("work"),"origin":.string("https://files.example.org")])
        let service = ComponentJSON.object(["connections":.array([row]),"operations":.array([
            .object(["connection":.string("work"),"execution":.object(["adapter":.string("host")])])])])
        let item = ComponentJSON.object(["id":.string("install"),"manifest":.object(["id":.string("demo"),
            "name":.string("Workspace"),"version":.string("1.0.0")]),"connectors":.object(["files":service])])
        let account = ComponentJSON.object(["id":.string("DDA6C9C4"),"name":.string("Work"),"method":.string("token"),
            "origin":row["origin"]!,"scopes":.array([.string("files.read"),.string("files.create")])])
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui:dark ? 18 : 14)
                for mode in ["connect","replace","oauth","gmail","gmailagent","vercel"] + ComponentMailProfile.allCases.map(\.rawValue) {
                    let replacing = mode == "replace"
                    let editor: ComponentAccountEditor
                    if let mail = ComponentMailProfile(rawValue:mode) {
                        let choice = ComponentJSON.object(["id":.string(mode),"origin":.string(mail.origin)])
                        let connector = ComponentJSON.object(["connections":.array([choice]),"operations":.array([
                            .object(["connection":.string(mode),"execution":.object(["adapter":.string("host")])])])])
                        var draft = ComponentAccountDraft(name:"Studio",declaration:mode,method:"appPassword",
                            subject:mail.preset ? "studio@icloud.com" : "studio@example.org",
                            scopeText:mail.sending ? "mail.draft, mail.send" : "mail.list")
                        if !mail.preset {
                            draft.mailServer = .init(host:"mail.example.org",port:mail.sending ? "587" : "993",startTLS:mail.sending)
                        }
                        editor = ComponentAccountEditor(preview:workspace,client:client,
                            item:item.updating("connectors",.object([mode:connector])),entry:choice,draft:draft,profiles:[])
                    } else if let restricted = ComponentOAuthService(rawValue:mode) {
                        let choice = ComponentJSON.object(["id":.string(mode),"origin":.string(restricted.origin)])
                        let connector = ComponentJSON.object(["connections":.array([choice]),"operations":.array([
                            .object(["connection":.string(mode),"execution":.object(["adapter":.string("host")])])])])
                        editor = ComponentAccountEditor(preview:workspace,client:client,
                            item:item.updating("connectors",.object([mode:connector])),entry:choice,draft:.init(),profiles:[])
                    } else if mode == "oauth" {
                        let profile = ComponentJSON.object(["origin":row["origin"]!,"declaration":.string("work"),"scopes":account["scopes"]!])
                        let draft = ComponentAccountDraft(name:"Demo",declaration:"work",method:"oauth",subject:"demo-user",scopeText:"files.read")
                        editor = ComponentAccountEditor(preview:workspace,client:client,item:item,entry:entry,draft:draft,profiles:[profile])
                    } else {
                        editor = ComponentAccountEditor(workspace:workspace,client:client,revision:1,item:item,
                            entry:entry,replacing:replacing ? account : nil)
                    }
                    // Exercise the sheet environment supplied by ComponentEntrySettings.
                    let body = editor.componentSettingsStyle().background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let height: CGFloat = ComponentOAuthService(rawValue:mode) == nil ? (replacing ? 555 : 605) : 300
                    let rect = NSRect(x:0,y:0,width:540,height:height)
                    let window = NSWindow(contentRect:rect,styleMask:[.titled,.closable],backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let view = NSHostingView(rootView:body)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(200))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let name = mode + (dark ? "-zh-dark" : "-en-light") + ".png"
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    try bytes.write(to:folder.appending(path:name))
                }
            }
        }
    }
}
#endif
