import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSignInIdentityTests {
    private let origin = "https://graph.microsoft.com"
    private let school = UUID(), personal = UUID()

    private var entry: ComponentJSON {
        .object(["id":.string("onedrive"),"origin":.string(origin)])
    }

    private var profile: ComponentJSON {
        .object(["id":.string("onedrive"),"origin":.string(origin),"declaration":.string("onedrive"),
            "callbackPath":.string("/oauth/onedrive"),
            "authorizationURL":.string("https://login.microsoftonline.com/common/oauth2/v2.0/authorize"),
            "externalScopes":.array(["openid","offline_access","User.Read","Files.Read"].map(ComponentJSON.string)),
            "verifiesIdentity":.bool(true),"scopes":.array([.string("drive.read"),.string("drive.download")]),
            "identities":.array([school,personal].map { id in
                .object(["id":.string(id.uuidString),"name":.string("University")])
            })])
    }

    @Test func sameNameNeverSelectsOrCopiesAConnection() throws {
        let choices = ComponentSignInIdentity.choices(profile)
        #expect(choices.count == 2 && Set(choices.map(\.id)) == [school,personal])
        #expect(!ComponentSignInIdentity.Target.undecided.permits(choices))
        #expect(ComponentSignInIdentity.Target.undecided.permits([]))
        #expect(ComponentSignInIdentity.Target.another.permits(choices))
        #expect(!ComponentSignInIdentity.Target.existing(school).permits([]))
        #expect(ComponentSignInIdentity.Target.existing(school).permits(choices))
        #expect(ComponentSignInIdentity.choices(profile.updating("verifiesIdentity",.bool(false))).isEmpty)
        var draft = ComponentAccountDraft(name:"My Drive",declaration:"onedrive",method:"oauth",scopeText:"drive.read")
        func payload(_ verified: Bool = true) -> ComponentClient.Payload? {
            draft.fields(installation:"drive",entry:"onedrive",choices:[entry],replacing:nil,
                         allowedOAuthScopes:profile.strings("scopes"),verifiesIdentity:verified)
        }
        #expect(payload(false) == nil)
        var result = try #require(payload())
        #expect(result["subject"] == .string("oauth"))
        #expect(!ComponentSignInIdentity.attach(UUID(),recovery:nil,profile:profile,to:&result))
        #expect(!ComponentSignInIdentity.attach(school,recovery:UUID(),profile:profile,to:&result))
        #expect(!ComponentSignInIdentity.attach(school,recovery:nil,profile:profile.updating("id",.string("outlook")),to:&result))
        #expect(ComponentSignInIdentity.attach(school,recovery:nil,profile:profile,to:&result))
        #expect(result["identity"] == .string(school.uuidString))
        #expect(result["secret"] == nil && result["subject"] == .string("oauth"))
        #expect(result["scopes"] == .array([.string("drive.read")]))
        #expect(result["name"] == .string("My Drive"))
        var recovery = try #require(payload())
        let connection = UUID()
        #expect(ComponentSignInIdentity.attach(nil,recovery:connection,profile:profile,to:&recovery))
        #expect(recovery["reauthorizeConnection"] == .string(connection.uuidString) && recovery["identity"] == nil)
        draft.subject = "tenant:user"
        #expect(payload() == nil)
        draft.subject = ""
        draft.scopeText = "drive.download"
        #expect(payload() == nil)
    }

    @Test func mismatchedSignInNeverReportsSuccessOrReplaysARequest() async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        var actions = [String]()
        let client = ComponentClient(area:nil) { input in
            let action = input["action"]?.stringValue ?? ""
            actions.append(action)
            switch action {
            case "catalog": return .object(["workspaceID":workspace,"revision":.number(1),"installations":.array([])])
            case "oauthBegin":
                #expect(input["identity"] == .string(school.uuidString))
                return .object(["flow":flow,"authorization":.string("https://example.org/authorize")])
            case "oauthPoll": return .object(["denied":.bool(true),"identityMismatch":.bool(true)])
            default: return .object([:])
            }
        }
        await client.refresh(force:true)
        let fields: ComponentClient.Payload = ["method":.string("oauth"),"workspaceID":workspace,
                                               "identity":.string(school.uuidString)]
        await #expect(throws:ComponentSignInIdentity.Mismatch.self) {
            try await client.signIn(fields,at:1) { _ in true }
        }
        #expect(actions == ["catalog","oauthBegin","oauthPoll","oauthCancel"])
        #expect(!client.busy)
    }

    #if DEBUG
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_IDENTITY_EVIDENCE"] != nil))
    func nativeOneDriveSignIn() async throws {
        let output = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_IDENTITY_EVIDENCE"]))
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.signin." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace(preview:true)
        let client = ComponentClient(area:nil) { _ in throw ServerError.invalidResponse }
        let service = ComponentJSON.object(["connections":.array([entry]),"operations":.array([
            .object(["id":.string("browse"),"connection":.string("onedrive"),"availability":.array([.string("view")]),
                     "execution":.object(["adapter":.string("host"),"version":.number(1),
                         "capability":.string("service"),"action":.string("read"),
                         "profile":.object(["id":.string("onedrive")])])])])])
        let item = ComponentJSON.object(["id":.string(UUID().uuidString),
            "manifest":.object(["id":.string("onedrive"),"name":.string("OneDrive"),"version":.string("1.0.0")]),
            "connectors":.object(["onedrive":service])])
        let draft = ComponentAccountDraft(name:"University",declaration:"onedrive",method:"oauth",scopeText:"drive.read")
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui:dark ? 18 : 14)
                let editor = ComponentAccountEditor(preview:workspace,client:client,item:item,entry:entry,
                    draft:draft,profiles:[profile],identity:school)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                    .font(type.uiFont(.body))
                let rect = NSRect(x:0,y:0,width:540,height:620)
                let window = NSWindow(contentRect:rect,styleMask:[.titled,.closable],backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let view = NSHostingView(rootView:editor)
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(250))
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let name = dark ? "U02-zh-dark.png" : "U02-en-light.png"
                try #require(image.representation(using:.png,properties:[:])).write(to:output.appending(path:name))
            }
        }
    }
    #endif
}
