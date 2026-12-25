import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSignInPresentationTests {
    #if DEBUG
    @Test func messagesAreDistinctLocalizedAndDoNotEchoResponseBodies() throws {
        typealias Failure = ComponentAccountAccess.Failure
        let suite = "aides.signin." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let errors: [Error] = [Failure.upgrade, Failure.offline, Failure.expired, Failure.invalidService,
                               Failure.browser, Failure.unknownResult, OAuthLoopbackReceiver.Failure.unavailable,
                               URLError(.notConnectedToInternet), ServerError.response(status:500,message:"sensitive")]
        var messages = Set<String>()
        for language in [AppLanguage.english,.simplifiedChinese] {
            local.language = language
            DesktopLocalization.$shared.withValue(local) {
                let unavailable = ["invalid","expired","missing","available","unregistered","offline","disabled",
                                   "withdrawn","incompatible"].map { Failure.unavailable(standard:true,status:$0) }
                let notices = ["idle","accepted","offline","rejected"].compactMap {
                    ComponentAccountAccess(pairedCallbacks:true,profiles:[],refreshStatus:$0).refreshNotice
                }
                #expect(notices.count == 2)
                let copy = unavailable + notices + errors.map { Failure.message($0,browser:false) }
                for message in copy {
                    #expect(!message.contains("sensitive"))
                    #expect(!message.isEmpty && messages.insert(message).inserted)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SIGNIN_EVIDENCE"] != nil))
    func nativeStandardForms() async throws {
        let output = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_SIGNIN_EVIDENCE"]))
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.signin." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace()
        let host = PairedDevice(name:"Studio")
        let origin = PairedDevice(name:"MacBook")
        workspace.state.devices = [origin,host]
        workspace.deviceID = origin.id
        workspace.files.board.host = host.id
        let client = ComponentClient(area:nil) { _ in throw ServerError.invalidResponse }
        let entry = ComponentJSON.object(["id":.string("atlas"),"origin":.string("https://api.example")])
        let connector = ComponentJSON.object(["connections":.array([entry]),"operations":.array([
            .object(["connection":.string("atlas"),"execution":.object(["adapter":.string("host"),
                "profile":.object(["id":.string("oauth.atlas")])])])])])
        let item = ComponentJSON.object(["id":.string("F178BE29"),"source":.string("github"),
            "official":.bool(true),"repository":.string("Aides-Project/comp-demo"),
            "manifest":.object(["id":.string("demo"),
            "name":.string("Workspace"),"version":.string("1.0.0")]),"connectors":.object(["atlas":connector])])
        let profile = ComponentJSON.object(["id":entry["id"]!,"origin":entry["origin"]!,"declaration":entry["id"]!,
            "standard":.bool(true),"externalScopes":.array([.string("items.read")]),"profileEpoch":.number(1),"semanticDigest":.string("fixture"),
            "issuer":.string("https://login.example"),"authorizationURL":.string("https://login.example/authorize"),
            "callbackPath":.string("/oauth/atlas"),"scopes":.array([.string("read")]),
            "name":.string("Atlas"),"nameZh":.string("图册")])
        let mail = ComponentJSON.object(["id":.string("fastmail"),"origin":.string(MailOAuthProvider.fastmail.origin)])
        let mailProfile = mail.updating("declaration",mail["id"]).updating("verifiesIdentity",.bool(true))
            .updating("callbackPath",.string("/oauth/fastmail"))
            .updating("authorizationURL",.string("https://api.fastmail.com/oauth/authorize"))
            .updating("issuer",mail["origin"]).updating("scopes",.array([.string("mail.list"),.string("mail.body")]))
        let mailConnector = ComponentJSON.object(["connections":.array([mail]),"operations":.array([
            .object(["id":.string("inbox"),"connection":.string("fastmail"),"availability":.array([.string("view")]),
                "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                "version":.number(1),"action":.string("read"),"profile":.object(["id":.string("fastmail")])])])])])
        let mailItem = item.updating("connectors",.object(["fastmail":mailConnector]))
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui:dark ? 18 : 14)
                for mode in ["standard","unavailable","fastmail"] {
                    let available = mode != "unavailable"
                    let isMail = mode == "fastmail"
                    let draft = ComponentAccountDraft(name:available ? "Work" : "",declaration:isMail ? "fastmail" : "atlas",
                        method:"oauth",scopeText:isMail ? "mail.list" : (available ? "read" : ""))
                    let editor = ComponentAccountEditor(preview:workspace,client:client,
                        item:isMail ? mailItem : item,entry:isMail ? mail : entry,
                        draft:draft,profiles:available ? [isMail ? mailProfile : profile] : [])
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let rect = NSRect(x:0,y:0,width:540,height:available ? 620 : 380)
                    let window = NSWindow(contentRect:rect,styleMask:[.titled,.closable],backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let view = NSHostingView(rootView:editor)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(260))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let name = mode + (dark ? "-zh-dark" : "-en-light") + ".png"
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    try bytes.write(to:output.appending(path:name))
                }
            }
        }
    }
    #endif
}
