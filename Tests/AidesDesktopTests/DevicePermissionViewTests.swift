import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DevicePermissionViewTests {
    @Test func folderRequestCarriesOnlyTheReviewedScopeAndPublishesNoPath() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appending(path: "aides-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Selected")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let chat = Chat(title: "Hidden title", role: .task, projectID: UUID(), areaID: UUID())
        let revision = UUID(), target = UUID(), workspace = UUID()
        let folder = try DeviceFolder(url: url, workspace: workspace, device: target, chat: chat,
                                      protected: [], version: revision)
        #expect(folder.grant.version == revision)
        for action in [DeviceAccessEdit.Action.publishFolder, .requestFolder] {
            var call = DeviceCall(.access, workspace: workspace)
            call.edit = .init(action, target: target, revision: revision, chat: chat,
                              folder: action == .publishFolder ? folder.grant : nil)
            let bytes = try AppJSON.encoder().encode(call)
            let wire = String(decoding: bytes, as: UTF8.self)
            #expect(!wire.contains(root.lastPathComponent) && !wire.contains(chat.title) && !wire.contains("bookmark"))
            #expect(wire.contains("Selected") == (action == .publishFolder))
            let decoded = try #require(try AppJSON.decoder().decode(DeviceCall.self, from: bytes).edit)
            #expect(decoded.target == target && decoded.area == chat.areaID && decoded.project == chat.projectID)
        }
    }

    @Test func localizedDeviceAccess() {
        for (key, value) in ["Allow system monitoring":"允许系统监测", "Allow file actions":"允许文件操作",
                             "Manage device access":"管理设备权限", "Cancel folder request":"取消文件夹请求"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == value)
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension DevicePermissionViewTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DEVICE_ACCESS_WINDOW"] != nil))
    func nativePermissions() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_DEVICE_ACCESS_WINDOW"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.device.ui." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        let local = PairedDevice(name: "Laptop"), peer = PairedDevice(name: "Studio")
        let chat = Chat(title: "Review documents", role: .task)
        workspace.state.devices = [local, peer]
        workspace.state.chats = [chat]
        workspace.files.board.host = peer.id
        workspace.deviceID = local.id
        var profile = DeviceProfile(local.id, alias: "", enabled: false)
        profile.access = DeviceAccess(managed: true)
        profile.access?.pending = FolderRequest(requester: peer.id, chat: chat)
        profile.systemGrant = UUID()
        workspace.files.board.profiles = [profile]
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                language.language = dark ? .simplifiedChinese : .english
                let typography = DesktopTypography(ui: dark ? 18 : 14)
                workspace.deviceID = dark ? peer.id : local.id
                let content = Form {
                    Section { DeviceControls(workspace: workspace, target: local.id) }
                }.formStyle(.grouped).environment(\.desktopTypography, typography)
                    .font(typography.uiFont(.body)).environment(\.colorScheme, dark ? .dark : .light)
                    .frame(width: 440, height: 690)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                @MainActor func switches(_ view: NSView) -> [NSSwitch] {
                    if let control = view as? NSSwitch { return [control] }
                    return view.subviews.flatMap { switches($0) }
                }
                let controls = switches(host)
                #expect(controls.count == 2)
                #expect(controls.allSatisfy { $0.isAccessibilityElement() })
                #expect(controls.filter { $0.state == .on }.count == 1)
                #expect(!window.isVisible)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: output.appending(path: dark ? "zh-dark.png" : "en-light.png"))
            }
        }
    }
}
#endif
