import AppKit
import SwiftUI

/// Keep selection and confirmation in the window which began the task.
/// Device agents without a user window have their own cancellable panels.
@MainActor
enum SourcePanel {
    static var bindingFolder: String {
        L10n.text("Choose a folder on this workspace host. Review access before saving the connection.")
    }

    static func choose(_ panel: NSOpenPanel, in parent: NSWindow?) async -> Bool {
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsOtherFileTypes = false
        panel.prompt = L10n.text("Choose")
        return await present(panel, in: parent) && panel.urls.count == 1 && panel.url?.isFileURL == true
    }

    static func present(_ panel: NSSavePanel, in parent: NSWindow?) async -> Bool {
        guard let parent, parent.isVisible, parent.attachedSheet == nil,
              !Task.isCancelled else { return false }
        let result = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        return result == .OK && parent.isVisible && !Task.isCancelled
    }

    static func showInformation(_ title: String, detail: String, in parent: NSWindow) async {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        await presentReadOnly(panel, in: parent, fit: true) { close in
            WorkspaceInformationContent(message: title + "\n" + detail, close: close)
        }
    }

    /// Manual AppKit sheets do not inherit SwiftUI's dismiss action. Only
    /// read-only content can use this path. System panels and confirmations
    /// keep their native response handling and never opt into dismissal.
    static func presentReadOnly<Content: View>(_ panel: NSPanel, in parent: NSWindow, fit: Bool = false,
        @ViewBuilder content: (@escaping @MainActor () -> Void) -> Content) async {
        guard parent.isVisible, parent.attachedSheet == nil, !Task.isCancelled else { return }
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        let close: @MainActor () -> Void = { [weak parent, weak panel] in
            guard let parent, let panel, parent.attachedSheet === panel, panel.attachedSheet == nil else { return }
            parent.endSheet(panel)
        }
        let host = NSHostingView(rootView: content(close).desktopWindowStyle())
        if fit { panel.setContentSize(host.fittingSize) }
        host.sizingOptions = []
        panel.contentView = host
        let focus = ManagementFocus()
        focus.capture(in: parent)
        let registration = ModalBackdrop.register(sheet: panel, action: close)
        await parent.beginSheet(panel)
        registration.invalidate()
        panel.contentView = nil
        if parent.isKeyWindow { focus.restore(in: parent) }
    }

    static func size(width: CGFloat = 480, height: CGFloat = 430) -> CGSize {
        let limit = ManagementLayout.preferred(NSApp?.keyWindow)
        return CGSize(width: min(width, limit.width), height: min(height, limit.height))
    }
}

/// The body can grow with the interface font. Keep both decisions visible.
struct SourceForm<Fields: View, Actions: View>: View {
    var height: CGFloat = 320
    @ViewBuilder var fields: () -> Fields
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14, content: fields)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(2)
            }
            Divider()
            SettingsActions(alignment: .trailing, actions: actions)
        }
        .padding(18)
        .frame(minWidth: 300, idealWidth: 480, maxWidth: .infinity,
               minHeight: 245, idealHeight: height, maxHeight: .infinity)
        .desktopWindowStyle()
        .privacySensitive()
    }
}
