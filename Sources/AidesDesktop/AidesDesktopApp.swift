import SwiftUI

// Use the SwiftUI property wrapper on both full Xcode and Command Line Tools.
typealias ViewState<Value> = SwiftUI.State<Value>

struct WorkspaceChatCommand {
    let perform: @MainActor () -> Void
}

extension FocusedValues {
    @Entry var manageComponents: WorkspaceChatCommand?
    @Entry var createWorkspaceChat: WorkspaceChatCommand?
}

struct WorkspaceCommands: Commands {
    @FocusedValue(\.manageComponents) private var components
    @FocusedValue(\.createWorkspaceChat) private var newChat
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button(L10n.text("Aides Help")) { NSWorkspace.shared.open(AidesSite.page("docs/getting-started")) }
            Button(L10n.text("Components")) { components?.perform() }.disabled(components == nil)
            Button(L10n.text("Marketplace")) { NSWorkspace.shared.open(AidesSite.page("marketplace")) }
        }
        CommandGroup(replacing: .newItem) {
            Button(L10n.text("New Chat")) { newChat?.perform() }
                .keyboardShortcut("n")
                .disabled(newChat == nil)
            Button(L10n.text("New Window")) { openWindow(id: "aides-workspace") }
                .keyboardShortcut("n", modifiers: [.command, .option])
        }
    }
}

@main
struct AidesDesktopApp: App {
    @ViewState private var workspace = Workspace(preview: CloudPreviewData.isPreview)
    @ViewState private var updates = DesktopUpdates()

    init() {
        // Install the shared delegate before a cold-launch notification tap.
        if !CloudPreviewData.isPreview && !ComponentPreview.requested {
            _ = RecordNotifications.shared.center
        }
    }

    var body: some Scene {
        WindowGroup(CloudPreviewData.isPreview || ComponentPreview.requested ? "Aides Preview" : "Aides", id: "aides-workspace") {
            if ComponentPreview.requested {
                ComponentPreview()
                    .modifier(DesktopWindowStyle(host: .scene))
            } else {
                WorkspaceView(workspace: workspace, updates: updates)
                    .environment(updates)
                    .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                    .menuStyle(.borderlessButton)
                    .modifier(DesktopWindowStyle(host: .scene))
                    .frame(minWidth: CloudPreviewData.isPreview ? 540 : 820, minHeight: 522)
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                        workspace.stopContextPreview()
                    }
                    .task {
                        guard !workspace.isPreview else { return }
                        updates.start()
                        await workspace.restore()
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1230, height: 800)
        .commands {
            WorkspaceCommands()
            CommandGroup(after: .appInfo) {
                if !ComponentPreview.requested && !workspace.isPreview && workspace.previewHost == nil {
                    if let host = ComponentUpdateHost.current(workspace),
                       host.workspace != nil, updates.componentResult(for: host) != .unsupported {
                        Text(verbatim: ComponentUpdateNotice(hostName: workspace.componentHostName).message)
                    }
                    CheckForUpdatesButton(workspace: workspace, updates: updates)
                        .accessibilityIdentifier("menu-check-for-updates")
                }
            }
        }

        Window(L10n.text("Software Update"), id: DesktopUpdateView.windowID) {
            DesktopUpdateView(host: ComponentUpdateHost.current(workspace), updates: updates, workspace: workspace) {
                updates.check(workspace: workspace)
            }
            .modifier(DesktopWindowStyle(host: .scene))
        }
        .defaultSize(width: 520, height: 465)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}

enum DesktopAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension View {
    /// Only Aides-owned windows may change their AppKit appearance. An accessory
    /// inherits its system panel's actual color scheme and native controls.
    func desktopWindowStyle(accessory: Bool = false) -> some View {
        modifier(DesktopWindowStyle(host: accessory ? .accessory : .window))
    }
}

struct DesktopWindowStyle: ViewModifier {
    enum Host { case scene, window, accessory }
    let host: Host
    @AppStorage("aides.appearance") private var appearance = DesktopAppearance.system
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @AppStorage(DesktopTypography.codeKey) private var codeSize = DesktopTypography.defaultCodeSize
    @AppStorage(DesktopTypography.contentKey) private var contentSize = DesktopTypography.defaultContentSize

    private var typography: DesktopTypography {
        DesktopTypography(ui: uiSize, code: codeSize, content: contentSize)
    }

    func body(content: Content) -> some View {
        let styled = content
            .background { if host != .accessory { DesktopWindowSurface() } }
            .desktopColors()
            .font(typography.uiFont(.body))
            .environment(\.desktopTypography, typography)
            .environment(\.locale, L10n.locale)
            .environment(\.layoutDirection, DesktopLocalization.shared.language.layoutDirection)

        switch host {
        case .scene:
            styled.buttonStyle(.desktopFlat).preferredColorScheme(appearance.colorScheme)
        case .window:
            styled.buttonStyle(.desktopFlat)
                .background {
                    HostedWindowAppearance(mode: appearance)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        case .accessory:
            styled
        }
    }
}

private struct DesktopWindowSurface: View {
    @Environment(\.desktopPalette) private var palette

    var body: some View { palette.surface.color.ignoresSafeArea() }
}

/// NSHostingView does not have a SwiftUI scene to consume preferredColorScheme.
/// Observe only its own enclosing window, never the active window or NSApp.
private struct HostedWindowAppearance: NSViewRepresentable {
    let mode: DesktopAppearance

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.mode = mode
    }

    final class Anchor: NSView {
        var mode = DesktopAppearance.system {
            didSet { if oldValue != mode { synchronize() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            synchronize()
        }

        private func synchronize() {
            guard let window else { return }
            // Changing AppKit appearance invalidates the SwiftUI environment.
            // Finish the current layout pass before applying the latest value.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                let name: NSAppearance.Name? = switch mode {
                case .system: nil
                case .light: .aqua
                case .dark: .darkAqua
                }
                if window.appearance?.name != name {
                    window.appearance = name.flatMap { NSAppearance(named: $0) }
                }
            }
        }
    }
}
