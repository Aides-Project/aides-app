import SwiftUI

/// Only a deliberate button press loads pixels. Losing either viewport or
/// window visibility consumes a pending attempt and purges the decoded scope.
struct MetPreviewPanel: View {
    let preview: MetPreview
    let language: AppLanguage
    @Environment(\.scenePhase) private var phase
    @ViewState private var visible = false
    @ViewState private var inWindow = false
    @ViewState private var requested = false
    @ViewState private var closedByUser = false

    private var available: Bool { visible && inWindow && phase == .active && preview.active() }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: preview.detail.title.isEmpty ? "The Met #" + preview.detail.objectID : preview.detail.title)
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            if preview.phase == .ready {
                Button { if available { requested = true } } label: {
                    Label(L10n.text("Preview open image from The Met", language: language), systemImage: "photo")
                }
                .buttonStyle(.desktopFlat).disabled(!available || requested)
                .accessibilityIdentifier("met-preview-open")
                Text(L10n.text("Rechecks image rights online. Visible for up to one minute.", language: language))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if available, preview.phase == .loading {
                ProgressView(L10n.text("Checking image rights…", language: language)).controlSize(.small)
            } else if available, let image = preview.image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: 640, maxHeight: 360, alignment: .leading)
                    .accessibilityHidden(true)
                Text(verbatim: preview.detail.citation)
                    .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Close preview", language: language)) { closedByUser = true; preview.end() }.buttonStyle(.desktopFlat)
            } else if closedByUser {
                Text(L10n.text("Preview closed. Open the object details again to request a new preview.", language: language))
                    .foregroundStyle(DesktopSecondary())
            } else {
                Text(L10n.text("Preview unavailable or expired. Request the object details again to check its current rights.", language: language))
                    .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
        }
        .privacySensitive()
        .accessibilityElement(children: .contain)
        .background { MonitorWindowVisibility { inWindow = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { visible = $0 }
        .onChange(of: available) {
            if !available && requested { preview.end() }
        }
        .task(id: requested && available) {
            if requested && available { await preview.load() }
        }
        .onDisappear { preview.end() }
    }
}
