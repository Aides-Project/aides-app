#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ResourcePresentationTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_RESOURCE_CAPTURE"] != nil))
    func pairedNativeForms() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_RESOURCE_CAPTURE"]))
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let name = "test.aides.resources." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:name))
        defer { defaults.removePersistentDomain(forName:name) }
        let localization = DesktopLocalization(preferences:defaults)
        let workspace = Workspace(preview:true)
        let host = PairedDevice(name:"Studio"), client = PairedDevice(name:"MacBook")
        workspace.deviceID = client.id
        workspace.files.board.host = host.id
        workspace.state.devices = [host,client]
        workspace.previewConnection(WorkspaceConnection(mode:.remote("https://fixture.invalid")))
        try await DesktopLocalization.$shared.withValue(localization) {
            for dark in [true,false] {
                localization.language = dark ? .simplifiedChinese : .english
                #expect(L10n.text("Resource device") == (dark ? "资源所在设备" : "Resource device"))
                let type = DesktopTypography(ui:dark ? 18 : 14)
                let form = Form {
                    Section {
                        ResourceDevices(workspace:workspace,requester:client.id)
                        ComponentFilePicker(workspace:workspace,binding:ResourceChoiceTests().binding,metricOnly:false,
                            current:.object([:]),choices:.constant(ComponentFileChoices()),error:.constant(nil))
                    } header: { DesktopSectionHeader(L10n.text("Resources")) }
                }.formStyle(.grouped).frame(width:dark ? 380 : 480,height:690)
                    .font(type.uiFont(.body)).environment(\.desktopTypography,type)
                    .environment(\.colorScheme,dark ? .dark : .light)
                let hosting = NSHostingView(rootView:form)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:hosting.fittingSize),
                    styleMask:.titled,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = hosting
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(200))
                hosting.layoutSubtreeIfNeeded()
                let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
                hosting.cacheDisplay(in:hosting.bounds,to:image)
                let bytes = try #require(image.representation(using:.png,properties:[:]))
                try bytes.write(to:root.appending(path:dark ? "resource-zh.png" : "resource-en.png"))
            }
        }
    }
}
#endif
