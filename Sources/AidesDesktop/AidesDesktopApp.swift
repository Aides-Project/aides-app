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
    @AppStorage("aides.appearance") private var appearance = DesktopAppearance.system
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @AppStorage(DesktopTypography.codeKey) private var codeSize = DesktopTypography.defaultCodeSize
    @AppStorage(DesktopTypography.contentKey) private var contentSize = DesktopTypography.defaultContentSize

    private var typography: DesktopTypography {
        DesktopTypography(ui: uiSize, code: codeSize, content: contentSize)
    }

    var body: some Scene {
        WindowGroup(CloudPreviewData.isPreview || ComponentPreview.requested ? "Aides Preview" : "Aides", id: "aides-workspace") {
            if ComponentPreview.requested {
                ComponentPreview()
                    .buttonStyle(.desktopFlat)
                    .desktopColors()
                    .font(typography.uiFont(.body))
                    .environment(\.desktopTypography, typography)
                    .preferredColorScheme(appearance.colorScheme)
                    .environment(\.locale, L10n.locale)
            } else {
                WorkspaceView(workspace: workspace, updates: updates)
                    .environment(updates)
                    .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                    .buttonStyle(.desktopFlat)
                    .desktopColors()
                    .menuStyle(.borderlessButton)
                    .font(typography.uiFont(.body))
                    .environment(\.desktopTypography, typography)
                    .environment(\.locale, L10n.locale)
                    .preferredColorScheme(appearance.colorScheme)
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
                    CheckForUpdatesButton(workspace: workspace, updates: updates)
                        .accessibilityIdentifier("menu-check-for-updates")
                }
            }
        }

        Window(L10n.text("Software Update"), id: DesktopUpdateView.windowID) {
            DesktopUpdateView(host: ComponentUpdateHost.current(workspace), updates: updates, workspace: workspace) {
                updates.check(workspace: workspace)
            }
                .buttonStyle(.desktopFlat)
                .desktopColors()
                .font(typography.uiFont(.body))
                .environment(\.desktopTypography, typography)
                .environment(\.locale, L10n.locale)
                .preferredColorScheme(appearance.colorScheme)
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
