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
                for replacing in [false,true] {
                    let body = ComponentAccountEditor(workspace:workspace,client:client,revision:1,item:item,
                        entry:entry,replacing:replacing ? account : nil)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let rect = NSRect(x:0,y:0,width:540,height:replacing ? 555 : 605)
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
                    let name = (replacing ? "replace" : "connect") + (dark ? "-zh-dark" : "-en-light") + ".png"
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    try bytes.write(to:folder.appending(path:name))
                }
            }
        }
    }
}
#endif
