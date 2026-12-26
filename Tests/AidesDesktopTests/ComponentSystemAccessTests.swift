import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentSystemAccessTests {
    private func profile(_ device: UUID = UUID(), grant: UUID? = UUID(), age: TimeInterval = 0) -> DeviceProfile {
        var result = DeviceProfile(device, alias: "Mac", enabled: false, now: .now.addingTimeInterval(-age))
        result.systemGrant = grant
        return result
    }

    private var draft: BindingDraft {
        BindingDraft(area: UUID(), installation: "monitor", kind: "connector", entry: .object(["id": .string("device")]))
    }

    @Test func explicitGrantWithoutFolderAccess() throws {
        let online = profile(), offline = profile(age: 35), legacy = profile(grant: nil)
        var unsupported = profile()
        unsupported.version = 2
        let choices = SystemSelection.choices([legacy, offline, online, unsupported])
        #expect(choices.count == 1)
        let first = try #require(choices.first)
        #expect(first.device == online.id && first.grant == online.systemGrant && !first.cloud)
        #expect(!online.enabled && !online.available)
        #expect(!draft.canSaveSystem(profiles: [online]))
        #expect(SystemSelection.choices([online, online]).isEmpty)
        #expect(!first.available(in: [online, profile(online.id)]))
        #expect(!first.available(in: [profile(online.id, grant: online.systemGrant, age: 60)]))
    }

    @Test func cloudChoiceIsExplicitAndBoundToOneDeviceAndGrant() throws {
        let first = profile(), other = profile(), replacement = profile(first.id)
        let pairs = [first, other]
        let choices = SystemSelection.choices(pairs)
        var draft = draft
        draft.selectSystem(choices[0].selector, profiles: pairs)
        #expect(draft.systemSelection == choices[0])
        #expect(draft.canSaveSystem(profiles: pairs))
        draft.allowSystemCloud(true, profiles: pairs)
        let cloud = try #require(draft.systemSelection)
        #expect(cloud.cloud && cloud.local == choices[0] && draft.value.flag("eligible"))
        #expect(draft.value.strings("resources") == [cloud.selector])
        draft.selectSystem(choices[0].selector, profiles: pairs)
        #expect(draft.systemSelection == cloud)
        draft.selectSystem(choices[1].selector, profiles: pairs)
        #expect(!draft.value.flag("eligible") && draft.systemSelection == choices[1])
        draft.selectSystem(choices[0].selector, profiles: pairs)
        draft.allowSystemCloud(true, profiles: pairs)
        let updated = [replacement, other]
        #expect(!draft.canSaveSystem(profiles: updated))
        #expect(!draft.canSaveSystem(profiles: [other]))
        #expect(draft.systemSelection == cloud)
        draft.selectSystem(SystemSelection.choices(updated)[0].selector, profiles: updated)
        #expect(!draft.value.flag("eligible") && draft.systemSelection?.grant == replacement.systemGrant)
        draft.selectSystem("", profiles: updated)
        #expect(draft.systemSelection == nil && !draft.canSaveSystem(profiles: updated))
    }

    @Test func noForgedTargetOrSilentUpgradeAndCanPauseAfterRevocation() throws {
        let live = profile()
        let valid = try #require(SystemSelection.choices([live]).first)
        var draft = draft
        draft.selectSystem("startup-cloud:" + valid.device.uuidString + ":" + valid.grant.uuidString, profiles: [live])
        #expect(draft.systemSelection == nil)
        draft.selectSystem(valid.selector, profiles: [live])
        draft.allowSystemCloud(true, profiles: [])
        #expect(!draft.value.flag("eligible") && draft.systemSelection == valid)
        draft.value = draft.value.updating("enabled", .bool(false))
        #expect(!draft.canSaveSystem(profiles: []))
        draft.value = draft.value.updating("id", .string("prior"))
        #expect(draft.canSaveSystem(profiles: []))
        draft.value = draft.value.updating("resources", .array([.string(valid.selector), .null]))
        #expect(!draft.canSaveSystem(profiles: [live]))
    }

    @MainActor @Test func localRevocationPrecedesBoardRefresh() {
        let workspace = Workspace(preview: true)
        let local = profile(), peer = profile()
        workspace.deviceID = local.id
        workspace.files.board.profiles = [local, peer]
        #expect(workspace.files.systemGrant == nil)
        #expect(workspace.systemMonitorProfiles.map(\.id) == [peer.id])
    }

    @Test func nativeSelectionCopyIsBilingual() {
        for (en, zh) in [
            "Device to monitor": "监测设备",
            "Share system metrics with cloud models": "与云端模型共享系统指标"
        ] {
            #expect(L10n.lookup(en, language: .english) == en)
            #expect(L10n.lookup(en, language: .simplifiedChinese) == zh)
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ComponentSystemAccessTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MONITOR_EVIDENCE"] != nil))
    func nativeDevicePicker() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_MONITOR_EVIDENCE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.monitor." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        let host = profile(), paired = profile()
        workspace.files.board.host = host.id
        workspace.deviceID = paired.id
        var draft = draft
        let profiles = [host, paired]
        draft.selectSystem(SystemSelection.choices(profiles)[0].selector, profiles: profiles)
        draft.allowSystemCloud(true, profiles: profiles)
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                language.language = dark ? .simplifiedChinese : .english
                let typography = DesktopTypography(ui: dark ? 18 : 14)
                let theme: DesktopTheme = dark ? .blueprint : .study
                let palette = theme.palette(dark: dark)
                for revoked in [false, true] {
                    workspace.files.board.profiles = revoked ? [paired] : profiles
                    let content = Form {
                        Section { ComponentSystemPicker(workspace: workspace, draft: .constant(draft)) }
                    }.formStyle(.desktopSettings)
                        .background(palette.surface.color)
                        .foregroundStyle(palette.text.color, palette.secondary.color)
                        .environment(\.desktopAccent, DesktopAccent(theme: theme))
                        .environment(\.desktopTypography, typography)
                        .font(typography.uiFont(.body)).environment(\.colorScheme, dark ? .dark : .light)
                        .frame(width: 480, height: 340)
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let view = NSHostingView(rootView: content)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(140))
                    view.layoutSubtreeIfNeeded()
                    @MainActor func selector(in parent: NSView) -> DesktopPickerTrigger? {
                        if let trigger = parent as? DesktopPickerTrigger { return trigger }
                        for child in parent.subviews {
                            if let result = selector(in: child) { return result }
                        }
                        return nil
                    }
                    let trigger = try #require(selector(in: view))
                    #expect(trigger.accessibilityRole() == .popUpButton)
                    let shown = try #require(trigger.accessibilityValue() as? String)
                    #expect(shown.contains(L10n.text("Unavailable")) == revoked)
                    #expect(!shown.contains(draft.systemSelection?.grant.uuidString ?? ""))
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let bytes = try #require(image.representation(using: .png, properties: [:]))
                    let name = (revoked ? "revoked-" : "selected-") + (dark ? "zh-dark" : "en-light") + ".png"
                    try bytes.write(to: folder.appending(path: name))
                }
            }
        }
    }
}
#endif
