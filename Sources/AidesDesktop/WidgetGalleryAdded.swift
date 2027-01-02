import AidesCore
import SwiftUI

/// The layout owns the list, including offscreen and unavailable instances.
/// Authorization to remove a tile never supplies authorization to load its source.
@MainActor
struct AddedWidget: Identifiable {
    let item: WidgetGridItem
    let token: UUID
    let title: String
    let source: String
    let size: String
    nonisolated var id: String { item.id }

    static func rows(_ client: ComponentClient) -> [Self] {
        let layout = client.widgetLayout
        guard let grid = layout.grid else { return [] }
        let cards = DashboardGridCards(client)
        return grid.visible.map { item in
            let size = WidgetGalleryCard.specification(item.size)
            let title: String
            let source: String
            if case .live(let page) = cards.content(item.id) {
                title = cards.title(item.id)
                let summary = client.pagePresentation(page).sourceSummary
                let package = client.members.first { $0["id"] == page["installation"] }
                let label = summary.isEmpty ? package?.componentName ?? "" : summary
                source = label == title ? "" : label
            } else {
                title = layout.isPlacing(item.id) ? L10n.text("Adding widget…") : L10n.text("Widget")
                let status = L10n.text("Unavailable")
                if let p = item.position, !layout.isPlacing(item.id) {
                    source = L10n.text("\(status), row \(p.row + 1), column \(p.column + 1)")
                } else {
                    source = ""
                }
            }
            return Self(item: item, token: layout.token, title: title, source: source, size: size)
        }
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmed
        return term.isEmpty || [title, source, size].contains { $0.localizedStandardContains(term) }
    }

    func canRemove(from layout: WidgetLayoutQueue) -> Bool {
        layout.canEdit && layout.token == token && !item.hidden &&
            layout.grid?[id] == item && !layout.pending.contains(id)
    }

    func remove(from layout: WidgetLayoutQueue) -> Bool {
        canRemove(from: layout) && layout.hide(id)
    }
}

struct WidgetGalleryAdded: View {
    let client: ComponentClient
    let query: String
    let valid: @MainActor () -> Bool
    let showAll: () -> Void

    var body: some View {
        let rows = AddedWidget.rows(client)
        let visible = rows.filter { $0.matches(query) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if visible.isEmpty {
                    VStack(spacing: 12) {
                        Text(rows.isEmpty ? L10n.text("No widgets yet") : L10n.text("No matching widgets."))
                        Button(L10n.text("All widgets"), action: showAll)
                            .buttonStyle(.desktopFlat)
                            .accessibilityIdentifier("widget-gallery-show-all")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }
                ForEach(visible) { row in
                    if row.id != visible.first?.id { Divider() }
                    entry(row)
                        .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 16)
        }
        .accessibilityIdentifier("widget-gallery-added-list")
    }

    private func entry(_ row: AddedWidget) -> some View {
        let layout = client.widgetLayout
        return SettingsPairLayout(stackedSpacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: row.title)
                if !row.source.isEmpty {
                    Text(verbatim: row.source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            SettingsPairLayout {
                Text(verbatim: row.size).monospacedDigit().desktopUIFont(.callout)
                Button(L10n.text("Remove")) {
                    guard valid() else { return }
                    _ = row.remove(from: layout)
                }
                .buttonStyle(.desktopFlat)
                .disabled(!row.canRemove(from: layout))
                .accessibilityLabel(Text(verbatim: [L10n.text("Remove from Dashboard"), row.title, row.source, row.size]
                    .filter { !$0.isEmpty }.joined(separator: "\n")))
                .accessibilityHint(Text(L10n.text("Keeps your data, access and component.")))
                .accessibilityIdentifier("widget-gallery-remove-" + row.id)
            }
        }
    }
}
