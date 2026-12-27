#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct GoogleDriveConsentPresentationTests {
    typealias CJ = ComponentJSON

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_GOOGLE_DRIVE_CONNECTORS"] != nil),
          arguments:GoogleDrivePurpose.allCases)
    func installedConsent(_ purpose: GoogleDrivePurpose) async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath:try #require(env["AIDES_GOOGLE_DRIVE_CONNECTORS"]))
        let name = purpose.rawValue
        let connector = try ComponentJSONDocument.decode(Data(contentsOf:root.appending(path:name + ".json")),path:name)
        let choice = try #require(ComponentAccountDraft.declarations(connector).first)
        let item = CJ.object(["id":.string(UUID().uuidString),"source":.string("github"),"official":.bool(true),
            "manifest":.object(["id":.string("google-drive"),"name":.string("Google Drive")]),
            "connectors":.object([name:connector])])
        let profile = CJ.object(["id":.string(name),"origin":.string(purpose.origin),"declaration":.string(name),
            "issuer":.string("https://accounts.google.com"),"authorizationURL":.string("https://accounts.google.com/o/oauth2/v2/auth"),
            "callbackPath":.string("/oauth/" + name),"verifiesIdentity":.bool(true),"drivePurpose":.string(name),
            "scopes":.array(purpose.scopes.sorted().map(CJ.string)),
            "externalScopes":.array(GoogleDrivePurpose.providerScopes.map(CJ.string))])
        let offered = purpose.offered(profile,connector:connector)
        try #require(Set(offered) == purpose.scopes)
        let limited = profile.updating("scopes",.array(purpose.required.sorted().map(CJ.string)))
        let initial = purpose.offered(limited,connector:connector)
        try #require(initial == purpose.required.sorted())
        let draft = ComponentAccountDraft(name:"Research",declaration:name,method:"oauth",
            scopeText:purpose.required.sorted().joined(separator:", "))
        let fields = try #require(draft.fields(installation:item.fieldID,entry:name,choices:[choice],replacing:nil,
            allowedOAuthScopes:offered,verifiesIdentity:true))
        #expect(fields["scopes"] == .array(purpose.required.sorted().map(CJ.string)))
        #expect(fields["secret"] == nil && fields["subject"] == .string("oauth"))
        var expanded = draft
        expanded.scopeText += ", drive.read"
        #expect(expanded.fields(installation:item.fieldID,entry:name,choices:[choice],replacing:nil,
            allowedOAuthScopes:initial,verifiesIdentity:true) == nil)
        guard let path = env["AIDES_GOOGLE_DRIVE_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.drive.consent." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace(preview:true)
        let client = ComponentClient(area:nil) { _ in
            Issue.record("Preview must not send any requests")
            throw ServerError.invalidResponse
        }
        try await DesktopLocalization.$shared.withValue(local) {
            for mode in ["available","pilot","missingReview","legacy"] {
                let dark = mode == "missingReview" || (["available","pilot"].contains(mode) && purpose == .agent)
                let availability = mode == "legacy" ? nil : (mode == "pilot" ? "available" : mode)
                let bounds = ManagementLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow)
                let panel = CGSize(width:min(600,bounds.width),height:min(650,bounds.height))
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui:dark ? 18 : 14)
                let editor = ComponentAccountEditor(preview:workspace,client:client,item:item,entry:choice,
                    draft:draft,profiles:[mode == "pilot" ? limited : profile],availability:availability)
                    .background(Color(nsColor:.windowBackgroundColor)).font(type.uiFont(.body))
                    .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                let view = NSHostingView(rootView:editor)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),styleMask:.borderless,
                    backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(220))
                view.layoutSubtreeIfNeeded()
                #expect(!window.isVisible)
                #expect(view.bounds.size == panel)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let bytes = try #require(image.representation(using:.png,properties:[:]))
                try bytes.write(to:directory.appending(path:"consent-" + name + "-" + mode + ".png"))
            }
        }
    }
}
#endif
