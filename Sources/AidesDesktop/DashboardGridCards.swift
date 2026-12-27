import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var dashboardWidgetSize: WidgetGridSize = .medium
    @Entry var dashboardWidgetPresentation: WidgetPresentation?
    @Entry var dashboardWidgetTitle: String?
}

/// Geometry alone never authorizes a panel. Resolve the displayed bindings and
/// duplicate titles once per dashboard update, not on every drag sample.
@MainActor
struct DashboardGridCards {
    enum Content: Equatable {
        case placing, unavailable, repair(ComponentJSON), live(ComponentJSON)
    }

    private let client: ComponentClient
    private let bindings: [String: ComponentJSON]
    private let titles: [String: String]

    init(_ client: ComponentClient) {
        self.client = client
        let members = Dictionary(grouping: client.members, by: \.fieldID)
        let visible = Dictionary(grouping: DashboardWidgetAccess.visible(client), by: \.fieldID)
        bindings = visible.compactMapValues { rows in
            guard rows.count == 1, let row = rows.first,
                  let packages = members[row.text("installation")], packages.count == 1,
                  let package = packages.first, package.canJoinArea, client.canUseComponents(for: package),
                  client.widgetLayout.matches(row, installation: package) else { return nil }
            return row
        }
        titles = Dictionary(client.destinations("widget").map { ($0.id, $0.name) },
                            uniquingKeysWith: { first, _ in first })
    }

    func title(_ id: String) -> String {
        guard let binding = bindings[id] else { return ccText("Widget", "小组件") }
        return titles[id] ?? client.entryTitle(binding)
    }

    func presentation(_ binding: ComponentJSON) -> WidgetPresentation? {
        guard let item = client.installations.first(where: { $0.fieldID == binding.text("installation") }),
              let template = item["widgetTemplates"]?[binding.text("entry")] else { return nil }
        return try? WidgetPresentation.parse(template)
    }

    func canMove(_ id: String) -> Bool {
        switch content(id) {
        case .live, .repair: true
        case .placing, .unavailable: false
        }
    }

    func content(_ id: String) -> Content {
        let layout = client.widgetLayout
        guard let item = layout.grid?[id], !item.hidden else { return .unavailable }
        if layout.isPlacing(id) { return .placing }
        guard let binding = bindings[id] else { return .unavailable }
        if layout.isPlaceholder(id) || client.accountIssue(for: binding) != nil ||
            DashboardWidgetAccess.needsRepair(binding, in: client) { return .repair(binding) }
        guard (try? client.visibleWidget(matching: binding)) != nil else { return .unavailable }
        return .live(binding)
    }
}
