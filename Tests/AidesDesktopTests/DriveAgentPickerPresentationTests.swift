#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct DriveAgentPickerPresentationTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_GOOGLE_DRIVE_EVIDENCE"] != nil))
    func isolatedStandaloneGrant() async throws {
        typealias CJ = ComponentJSON
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_GOOGLE_DRIVE_EVIDENCE"])
        let directory = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.driveagentpicker." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:defaults), workspace = Workspace(preview:true)
        let area = UUID(), install = UUID().uuidString
        let agent = GoogleDrivePurpose.agent
        let entry = CJ.string(agent.rawValue), origin = CJ.string(agent.origin)
        let service = CJ.object(["connections":.array([.object(["id":entry,"origin":origin])])])
        let profile = CJ.object(["id":entry,"declaration":entry,"origin":origin,"drivePurpose":entry,
            "scopes":.array(agent.scopes.sorted().map(CJ.string)),
            "verifiesIdentity":.bool(true),"callbackPath":.string("/oauth/" + agent.rawValue),
            "pickerClientID":.string("456-agent.apps.googleusercontent.com"),"pickerEnabled":.bool(true),
            "issuer":.string("https://accounts.google.com"),"authorizationURL":.string("https://accounts.google.com/o/oauth2/v2/auth"),
            "externalScopes":.array(GoogleDrivePurpose.providerScopes.map(CJ.string))])
        let item = CJ.object(["id":.string(install),"memberAreas":.array([.string(area.uuidString)]),
            "connectors":.object([agent.rawValue:service])])
        let catalog = CJ.object(["workspaceID":.string(UUID().uuidString),"revision":.number(4),"memberships":.bool(true),
            "areaEnabled":.bool(true),"connections":.array([]),"installations":.array([item])])
        try await DesktopLocalization.$shared.withValue(local) {
            for mode in ["enabled","narrow","missing","offline","legacy"] {
                var checked = false
                let client = ComponentClient(area:area) { input in
                    switch input["action"] {
                    case .string("catalog"): return catalog
                    case .string("revision"): return .object(["revision":.number(4),"workspaceAccounts":.bool(true)])
                    case .string("oauthProfiles"):
                        checked = true
                        if mode == "offline" { throw URLError(.notConnectedToInternet) }
                        let supplied = mode == "legacy" ? profile.updating("pickerClientID",nil) : profile
                        #expect(input["entry"] == entry && input["connection"] == nil)
                        return .object(["clientCallback":.bool(true),
                            "availability":.string(mode == "missing" ? "missingReview" : "available"),
                            "profiles":.array(mode == "missing" ? [] : [supplied])])
                    default: Issue.record("Unexpected grant action"); throw ServerError.invalidResponse
                    }
                }
                await client.refresh()
                let scope = try #require(DriveAgentPickerScope(client:client,installation:install,revision:4))
                let dark = mode == "narrow" || mode == "offline"
                local.language = dark ? .simplifiedChinese : .english
                let typography = DesktopTypography(ui:dark ? 18 : 14)
                let picker = DriveAgentPicker(workspace:workspace,client:client,scope:scope)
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
                window.setContentSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let bytes = try #require(image.representation(using:.png,properties:[:]))
                try bytes.write(to:directory.appending(path:"agent-picker-" + mode + ".png"))
            }
        }
    }
}
#endif
