import SwiftUI

/// Only a deliberate button press loads pixels. Losing either viewport or
/// window visibility consumes a pending attempt and purges the decoded scope.
struct MetPreviewPanel: View {
    let preview: MetPreview
    let chinese: Bool
    @Environment(\.scenePhase) private var phase
    @ViewState private var visible = false
    @ViewState private var inWindow = false
    @ViewState private var requested = false
    @ViewState private var closedByUser = false

    private var available: Bool { visible && inWindow && phase == .active && preview.active() }
    private func label(_ english: String, _ chineseText: String) -> String { chinese ? chineseText : english }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: preview.detail.title.isEmpty ? "The Met #" + preview.detail.objectID : preview.detail.title)
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            if preview.phase == .ready {
                Button { if available { requested = true } } label: {
                    Label(label("Preview open image from The Met", "预览大都会艺术博物馆的开放图像"), systemImage: "photo")
                }
                .buttonStyle(.desktopFlat).disabled(!available || requested)
                .accessibilityIdentifier("met-preview-open")
                Text(label("Rechecks image rights online. Visible for up to one minute.",
                           "将联网复核图像权利，最多显示一分钟。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if available, preview.phase == .loading {
                ProgressView(label("Checking image rights…", "正在核验图像权利…")).controlSize(.small)
            } else if available, let image = preview.image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: 640, maxHeight: 360, alignment: .leading)
                    .accessibilityHidden(true)
                Text(verbatim: preview.detail.citation)
                    .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
                Button(label("Close preview", "关闭预览")) { closedByUser = true; preview.end() }.buttonStyle(.desktopFlat)
            } else if closedByUser {
                Text(label("Preview closed. Open the object details again to request a new preview.",
                           "预览已关闭。再次打开作品详情可申请新的预览。")).foregroundStyle(DesktopSecondary())
            } else {
                Text(label("Preview unavailable or expired. Request the object details again to check its current rights.",
                           "预览不可用或已过期。请再次查看作品详情，核对当前图像权利。"))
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
