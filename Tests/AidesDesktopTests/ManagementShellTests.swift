import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ManagementShellTests {
    @Test func preferredSizeStaysWithinScreenAndParent() {
        let display = CGSize(width: 1440, height: 900)
        #expect(ManagementLayout.preferred(screen: display, parent: display) == CGSize(width: 1160, height: 780))
        #expect(ManagementLayout.preferred(screen: display, parent: .init(width: 820, height: 522))
            == CGSize(width: 796, height: 498))
        #expect(ManagementLayout.preferred(screen: .init(width: 1000, height: 700), parent: display)
            == CGSize(width: 968, height: 646))
        #expect(ManagementLayout.preferred(screen: display, parent: .init(width: 320, height: 300))
            == CGSize(width: 296, height: 276))
    }

    @Test func sidebarAndInsetsFollowAvailableWidthAndInterfaceSize() {
        for font in DesktopTypography.uiRange {
            let breakpoint = CGFloat(570 + max(0, font - 13) * 14)
            for width: CGFloat in [320, 550, breakpoint, breakpoint + 1, 650, 704, 705, 820, 979, 980, 1160] {
                let layout = ManagementLayout(size: .init(width: width, height: 300), font: CGFloat(font))
                #expect(layout.compact == (width <= breakpoint))
                #expect(layout.inset == (width < 705 ? 16 : width < 980 ? 22 : 38))
                #expect(layout.bodyWidth + layout.inset * 2 + layout.sidebar == width)
                if layout.compact {
                    #expect(layout.drawerWidth <= width - 36)
                    #expect(layout.drawerWidth >= 208)
                } else {
                    #expect((176...226).contains(layout.sidebar))
                }
            }
        }
    }

    @Test func existingHistoryButtonsKeepTheirIdentifiers() {
        func toolbar(_ name: String) -> ManagementToolbar {
            ManagementToolbar(compact: true, title: "Example", showSidebar: {}, done: {},
                              back: {}, forward: {}, canBack: true, canForward: false, identifier: name)
        }
        #expect(toolbar("settings").toolIdentifier("arrow.left") == "settings-history-back")
        #expect(toolbar("settings").toolIdentifier("arrow.right") == "settings-history-forward")
        #expect(toolbar("component-center").toolIdentifier("arrow.left") == "component-center-arrow.left")
        #expect(toolbar("component-center").toolIdentifier("sidebar.left") == "component-center-sidebar.left")
    }

    @MainActor @Observable fileprivate final class Probe {
        var drawer = false
        var enabled: Bool?
        var editors = Set<UUID>()
    }

    private struct Editor: View {
        let probe: Probe
        @Environment(\.isEnabled) private var enabled
        @ViewState private var id = UUID()

        var body: some View {
            Text("Sample")
                .onAppear { probe.editors.insert(id) }
                .onChange(of: enabled, initial: true) { probe.enabled = enabled }
        }
    }

    private struct Example: View {
        @Bindable var probe: Probe

        var body: some View {
            ManagementShell(drawer: $probe.drawer, onEscape: {}) { _ in
                Text("Navigation")
            } toolbar: { layout in
                ManagementToolbar(compact: layout.compact, title: "Sample", showSidebar: { probe.drawer = true },
                                  done: {}, back: {}, forward: {}, canBack: true, canForward: false, identifier: "test")
            } content: { layout in
                ManagementScroll(layout: layout, destination: "page") { Editor(probe: probe) }
            }
            .environment(\.desktopTypography, DesktopTypography(ui: 20))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func drawerDisablesUnderlyingEditorWithoutRecreatingIt() async throws {
        _ = NSApplication.shared
        let probe = Probe()
        let host = NSHostingView(rootView: Example(probe: probe))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 820, height: 522),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        defer { window.close() }
        @MainActor func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        #expect(probe.enabled == true)
        window.setContentSize(.init(width: 320, height: 300))
        try await settle()
        probe.drawer = true
        try await settle()
        #expect(probe.enabled == false)
        window.setContentSize(.init(width: 820, height: 522))
        try await settle()
        #expect(!probe.drawer)
        #expect(probe.enabled == true)
        #expect(probe.editors.count == 1)
        #expect(!window.isVisible)
    }
}
