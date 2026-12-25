#if DEBUG
import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct GoogleDrivePickerPresentationTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_GOOGLE_DRIVE_EVIDENCE"] != nil))
    func isolatedNativePicker() async throws {
        typealias CJ = ComponentJSON
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_GOOGLE_DRIVE_EVIDENCE"])
        let directory = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.drivepicker." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:defaults), workspace = Workspace(preview:true)
        let area = UUID(), install = CJ.string(UUID().uuidString), connection = CJ.string(UUID().uuidString)
        let entry = CJ.string("googledrive"), origin = CJ.string(GoogleDrivePurpose.view.origin)
        let service = CJ.object(["connections":.array([.object(["id":entry,"origin":origin])]),
            "operations":.array([.object(["connection":entry,"execution":.object(["adapter":.string("host")])])])])
        let profile = CJ.object(["id":entry,"declaration":entry,"origin":origin,"drivePurpose":entry,
            "pickerClientID":.string("123-test.apps.googleusercontent.com"),
            "scopes":.array(GoogleDrivePurpose.view.scopes.sorted().map(CJ.string)),
            "verifiesIdentity":.bool(true),"callbackPath":.string("/oauth/googledrive"),
            "issuer":.string("https://accounts.google.com"),"authorizationURL":.string("https://accounts.google.com/o/oauth2/v2/auth"),
            "externalScopes":.array(GoogleDrivePurpose.providerScopes.map(CJ.string))])
        let account = profile.updating("installation",install).updating("entry",entry)
            .updating("method",.string("oauth")).updating("id",connection)
        let item = CJ.object(["id":install,"memberAreas":.array([.string(area.uuidString)]),
            "connectors":.object(["googledrive":service])])
        let catalog = CJ.object(["workspaceID":.string(UUID().uuidString),"revision":.number(4),"memberships":.bool(true),
            "areaEnabled":.bool(true),"connections":.array([account]),"installations":.array([item])])
        let binding = CJ.object(["kind":.string("connector"),"area":.string(area.uuidString),"connection":connection,
            "installation":install,"entry":entry,"operations":.array([.string("browse")]),"resources":.array([.string("Test-ID")])])
        let selected = CJ.object(["id":.string("Test-ID"),"title":.string("Research"),"type":.string("folder")])
        try await DesktopLocalization.$shared.withValue(local) {
            for mode in ["enabled","authorized","missing","offline","legacy"] {
                var checked = false
                let client = ComponentClient(area:area) { input in
                    switch input["action"] {
                    case .string("catalog"): return catalog
                    case .string("revision"): return .object(["revision":.number(4),"workspaceAccounts":.bool(true)])
                    case .string("oauthProfiles"):
                        checked = true
                        if mode == "offline" { throw URLError(.notConnectedToInternet) }
                        let supplied = mode == "legacy" ? profile.updating("pickerClientID",nil) : profile
                        return .object(["clientCallback":.bool(true),
                            "availability":.string(mode == "missing" ? "missingReview" : "available"),
                            "profiles":.array(mode == "missing" ? [] : [supplied.updating("pickerEnabled",.bool(mode != "authorized"))])])
                    case .string("googleDriveChoices"):
                        #expect(mode != "offline" && mode != "missing" && input["selectedID"] == .string("Test-ID"))
                        return .object(["status":.string("ok"),"items":.array([selected])])
                    default: throw ServerError.invalidResponse
                    }
                }
                await client.refresh()
                let scope = try #require(GoogleDriveChoiceScope(client:client,binding:binding,revision:4))
                let choice = try GoogleDriveSelection(scope:scope,item:.init(selected))
                let dark = mode == "authorized" || mode == "offline"
                local.language = dark ? .simplifiedChinese : .english
                let typography = DesktopTypography(ui:dark ? 18 : 14)
                let picker = GoogleDriveResourcePicker(workspace:workspace,client:client,scope:scope,
                    draft:.constant(BindingDraft(existing:binding)),files:.constant(.init()),
                    selection:.constant(["offline","missing"].contains(mode) ? nil : choice),choosing:.constant(false))
                let width:CGFloat = dark ? 334 : 470
                let view = NSHostingView(rootView:picker.padding(16).frame(width:width,alignment:.leading)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                    .font(typography.uiFont(.body)))
                let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:480),
                    styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(200))
                try #require(checked)
                let size = view.fittingSize
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let bytes = try #require(image.representation(using:.png,properties:[:]))
                try bytes.write(to:directory.appending(path:"picker-" + mode + ".png"))
            }
        }
    }
}
#endif
