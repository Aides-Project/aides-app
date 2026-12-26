#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct DeviceAppearanceTests {
    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func currentDeviceAndAutomaticTargetUseDifferentOptions(_ language: AppLanguage) throws {
        let suite = "aides.device-appearance." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        localization.language = language
        DesktopLocalization.$shared.withValue(localization) {
            let workspace = Workspace(preview: true)
            let local = PairedDevice(name: "Studio")
            let other = PairedDevice(name: "Studio")
            workspace.state.devices = [other, local]
            workspace.deviceID = local.id
            workspace.files.board.host = other.id
            let access = workspace.deviceAccessOptions
            let targets = workspace.deviceTargetOptions(L10n.text("Automatic"))
            #expect(access.map(\.value) == [nil, other.id])
            #expect(targets.map(\.value) == [nil, other.id, local.id])
            #expect(targets.first?.title == (language == .english ? "Automatic" : "自动"))
            #expect(access.first?.title == targets.last?.title)
            #expect(access.first?.title == workspace.deviceLabel(local.id))
            #expect(access.last?.title == workspace.deviceLabel(other.id))
            #expect(access.first?.title != access.last?.title)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func themedTargetInANarrowAttachmentPopover() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Example", role: .task)
        let device = PairedDevice(name: String(repeating: "窄屏 Mac ", count: 8))
        workspace.state.devices = [device]
        workspace.files.targets[chat.id] = device.id
        let label = workspace.deviceLabel(device.id)
        let host = NSHostingView(rootView: TargetPicker(workspace: workspace, chat: chat) {
            Issue.record("A redraw must not select a device")
        }
        .environment(\.desktopTypography, DesktopTypography(ui: 20))
        .environment(\.desktopAccent, DesktopAccent(theme: .study))
        .environment(\.colorScheme, .dark)
        .frame(width: 258, alignment: .leading))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        func controls(_ view: NSView) -> [DesktopPickerTrigger] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            if let picker = view as? DesktopPickerTrigger, !picker.bounds.isEmpty { return [picker] }
            return view.subviews.flatMap { controls($0) }
        }
        let pickers = controls(host)
        try #require(pickers.count == 1)
        let picker = pickers[0]
        #expect(picker.accessibilityLabel() == L10n.text("Target device"))
        #expect(picker.accessibilityValue() as? String == label)
        #expect(host.bounds.insetBy(dx: -1, dy: -1).contains(picker.convert(picker.bounds, to: host)))
        #expect(workspace.files.targets[chat.id] == device.id)
    }
}
#endif
