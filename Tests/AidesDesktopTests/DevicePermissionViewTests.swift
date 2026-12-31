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
        for action in [DeviceFolderEdit.Action.publishFolder, .requestFolder] {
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

    @Test func deviceSettingsSearchTargetsSpecificActionsInBothLanguages() {
        for (key, value) in ["Stop sharing folder": "停止共享文件夹", "Cancel folder request": "取消文件夹请求",
                             "Device alias": "设备别名", "Unpair device": "撤销配对"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == value)
            #expect(SettingsPane.devices.matches(key))
            #expect(SettingsPane.devices.matches(value))
        }
        for key in ["Device permissions", "管理设备权限", "Allow system monitoring", "允许文件操作"] {
            #expect(!SettingsPane.devices.matches(key))
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI
import Synchronization

extension DevicePermissionViewTests {
    private enum Scenario: String, CaseIterable { case shared, incoming, outgoing, expired, retry }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DEVICE_ACCESS_WINDOW"] != nil))
    func pairedDeviceActions() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_DEVICE_ACCESS_WINDOW"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.device.ui." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        _ = NSApplication.shared
        // A SwiftPM test process can render an offscreen view before AppKit
        // starts its accessibility server. Do not rely on a preceding suite.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                language.language = dark ? .simplifiedChinese : .english
                for scenario in Scenario.allCases {
                    try await exercise(scenario, dark: dark, output: output)
                }
            }
        }
    }

    private func exercise(_ scenario: Scenario, dark: Bool, output: URL) async throws {
        let workspace = Workspace(preview: true)
        let here = PairedDevice(name: "Studio"), peer = PairedDevice(name: "Studio")
        let target = scenario == .outgoing || scenario == .shared ? peer : here
        let other = target.id == peer.id ? here : peer
        let chat = Chat(title: "Review documents", role: .task)
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        workspace.state.devices = [target, other]
        workspace.state.chats = scenario == .shared || scenario == .retry ? [] : [chat]
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .headless }, permits: { _, _ in false }) }
        // Start with no client. The DEBUG bridge fixture does not start a
        // device worker, open a keychain, register or launch Apple adapters.
        workspace.files.start(workspace, id: cursor.workspaceID, device: here.id)
        defer { workspace.files.stop() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FolderSettingsPeer.self]
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = try ServerClient.$testSession.withValue(session) {
            ServerClient(endpoint: try ServerEndpoint("https://127.0.0.1:58162"),
                         credential: .init(token: "synthetic", deviceID: here.id),
                         requests: ConnectionRequests(revoked: {}))
        }
        workspace.previewPeer(client, cursor: cursor)
        try #require(workspace.currentWorkspaceID == cursor.workspaceID)
        workspace.files.board.host = peer.id
        workspace.files.board.aliases = [DeviceAlias(here.id, value: ""), DeviceAlias(peer.id, value: "")]
        var targetProfile = DeviceProfile(target.id, alias: "")
        var expected: DeviceFolderEdit.Action?
        switch scenario {
        case .shared:
            targetProfile.grant = FolderGrant(workspace: cursor.workspaceID, device: target.id, area: nil, project: nil,
                                               label: "Examples", listing: [])
            expected = .clearFolder
        case .incoming, .outgoing, .expired:
            targetProfile.folderRequest = FolderRequest(requester: other.id, chat: chat,
                                                        expires: .now.addingTimeInterval(scenario == .expired ? -60 : 600))
            if scenario != .expired { expected = .cancelFolder }
        case .retry:
            _ = await workspace.files.registration.refresh(device: here.id, local: false) {
                DeviceReply(DeviceBoard())
            } register: { _ in throw ServerError.invalidResponse }
            try #require(workspace.files.registration.issue == .registration)
        }
        workspace.files.board.profiles = [DeviceProfile(other.id, alias: "")]
        if scenario != .retry { workspace.files.board.profiles.append(targetProfile) }
        var after = workspace.files.board
        if let index = after.profiles.firstIndex(where: { $0.id == target.id }) {
            after.accessSequence = (after.accessSequence ?? 0) + 1
            after.profiles[index].folderRevision = UUID()
            after.profiles[index].folderRequest = nil
            if expected == .clearFolder { after.profiles[index].grant = nil }
        }
        let reply = try AppJSON.encoder().encode(DeviceReply(after))
        FolderSettingsPeer.snapshot.withLock { $0 = (reply, []) }
        defer { FolderSettingsPeer.snapshot.withLock { $0 = (Data(), []) } }

        let typography = DesktopTypography(ui: dark ? 18 : 14)
        let theme: DesktopTheme = dark ? .study : .sunlitIsle
        let palette = theme.palette(dark: dark)
        let size = CGSize(width: dark ? 390 : 650, height: 820)
        let content = ServerDeviceSettingsView(workspace: workspace, devicesOnly: true)
            .environment(\.desktopTypography, typography).font(typography.uiFont(.body))
            .environment(\.desktopAccent, DesktopAccent(theme: theme)).environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, L10n.locale)
            .frame(width: size.width, height: size.height).background(palette.surface.color)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        var views = [host as NSView]
        while let next = views.popLast() {
            #expect(!(next is NSSwitch) && !(next is DesktopPickerTrigger))
            views += next.subviews
        }
        #expect(!window.isVisible)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: output.appending(path: (dark ? "zh-" : "en-") + scenario.rawValue + ".png"))

        let buttons = actions(host, window: window)
        let targetName = workspace.deviceLabel(target.id)
        let peerName = workspace.deviceLabel(other.id)
        #expect(targetName != peerName)
        #expect(buttons[L10n.text("Unpair device") + " · " + targetName] != nil)
        #expect(buttons[L10n.text("Unpair device") + " · " + peerName] != nil)
        let stop = L10n.text("Stop sharing folder") + " · Examples · " + targetName
        let cancel = L10n.text("Cancel folder request") + " · " + targetName
        let choose = L10n.text("Choose a folder on this Mac…") + " · " + targetName
        let retry = L10n.text("Retry") + " · " + targetName
        #expect((buttons[stop] != nil) == (scenario == .shared))
        #expect((buttons[cancel] != nil) == (expected == .cancelFolder))
        #expect((buttons[choose] != nil) == (scenario == .incoming))
        #expect((buttons[retry] != nil) == (scenario == .retry))
        try #require(FolderSettingsPeer.snapshot.withLock { $0.requests.isEmpty })
        if scenario == .expired { return }
        let action = expected == nil ? retry : expected == .clearFolder ? stop : cancel
        let button = try #require(buttons[action], "Missing action \(action), got \(buttons.keys.sorted())")
        try #require(button.isAccessibilityEnabled?() == true)
        try #require(button.accessibilityPerformPress?() == true)
        if let expected {
            for _ in 0..<100 where workspace.files.board.profiles.last?.folderRevision == targetProfile.folderRevision {
                try await Task.sleep(for: .milliseconds(20))
            }
            let requests = FolderSettingsPeer.snapshot.withLock { $0.requests }
            try #require(requests.count == 1)
            let message = try AppJSON.decoder().decode(DeviceCall.self, from: requests[0])
            let edit = try #require(message.edit)
            #expect(message.workspace == cursor.workspaceID && message.action == .access)
            #expect(edit.action == expected && edit.target == target.id && edit.revision == targetProfile.folderRevision)
            #expect(edit.chat == nil && edit.folder == nil && edit.area == nil && edit.project == nil)
            #expect(workspace.files.board.profiles.last?.folderRevision == after.profiles.last?.folderRevision)
            #expect(workspace.files.board.profiles.last?.samplingID == targetProfile.samplingID)
            #expect(workspace.files.board.profiles.last?.grant == nil && workspace.files.board.profiles.last?.folderRequest == nil)
            #expect(workspace.files.warning == nil)
            // A second click carrying the old revision cannot revoke or cancel
            // another folder that took this request's place.
            await workspace.files.change(expected, on: targetProfile)
            #expect(FolderSettingsPeer.snapshot.withLock { $0.requests.count } == 1)
            #expect(workspace.files.warning == "Access changed or expired. Check the target device and try again.")
        } else {
            #expect(FolderSettingsPeer.snapshot.withLock { $0.requests.isEmpty })
        }
    }

    private func actions(_ host: NSView, window: NSWindow) -> [String: AnyObject] {
        // Prime only this process's AX tree, then traverse the test view.
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
        var stack: [AnyObject] = [host], seen = Set<ObjectIdentifier>(), buttons = [String: AnyObject]()
        while let item = stack.popLast(), seen.count < 500 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityRole?() == .button {
                for label in [item.accessibilityTitle?(), item.accessibilityLabel?()].compactMap({ $0 }) {
                    buttons[label] = item
                }
            }
            stack += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return buttons
    }
}

/// Only the synthetic session installs this URLProtocol. Never opens a socket.
private final class FolderSettingsPeer: URLProtocol, @unchecked Sendable {
    static let snapshot = Mutex<(reply: Data, requests: [Data])>((Data(), []))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard request.httpMethod == "POST", let url = request.url, url.absoluteString == "https://127.0.0.1:58162/api/v1/device-files",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
              let body = body() else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let reply = Self.snapshot.withLock { $0.requests.append(body); return $0.reply }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 4096 {
            let count = stream.read(&buffer, maxLength: 1024)
            if count == 0 { return data }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}
#endif
