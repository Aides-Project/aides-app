import AppKit
import SwiftUI

/// Keep selection and confirmation in the window which began the task.
/// Device agents without a user window have their own cancellable panels.
@MainActor
enum SourcePanel {
    static var bindingFolder: String {
        L10n.text("Choose a folder on this workspace host. Review access before saving the connection.")
    }

    static func choose(_ panel: NSOpenPanel) async -> Bool {
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsOtherFileTypes = false
        panel.prompt = L10n.text("Choose")
        return await present(panel) && panel.urls.count == 1 && panel.url?.isFileURL == true
    }

    static func present(_ panel: NSSavePanel) async -> Bool {
        guard let parent = NSApp.keyWindow, parent.isVisible, parent.attachedSheet == nil,
              !Task.isCancelled else { return false }
        let result = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        return result == .OK && parent.isVisible && !Task.isCancelled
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
    @AppStorage(DesktopTypography.uiKey) private var size = DesktopTypography.defaultUISize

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
        .desktopUIFont(.body)
        .environment(\.desktopTypography, DesktopTypography(ui: size))
        .desktopColors()
        .privacySensitive()
    }
}
