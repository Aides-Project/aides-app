import AidesCore
import Foundation

/// A repair card is not a page. It never enters pages(), destinations(),
/// the operation gateway or the widget editor's list of authorized grants.
@MainActor
enum DashboardWidgetAccess {
    static func visible(_ client: ComponentClient) -> [ComponentJSON] {
        guard client.areaEnabled else { return [] }
        let active = client.displayPages("widget")
        let known = Set(active.map(\.fieldID))
        let repairs = client.bindings.filter { row in
            row.text("kind") == "widget" && row.items("projects").isEmpty &&
            row.flag("configuredEnabled") && !known.contains(row.fieldID) &&
            client.members.contains(where: { $0.canJoinArea && $0["id"] == row["installation"] && client.canUseComponents(for: $0) })
        }
        return (active + repairs).filter { $0["widgetLayout"]?.flag("hidden") != true }.sorted { lhs, rhs in
            let a = lhs["widgetLayout"]?["order"]?.intValue ?? lhs["order"]?.intValue ?? Int.max
            let b = rhs["widgetLayout"]?["order"]?.intValue ?? rhs["order"]?.intValue ?? Int.max
            return a == b ? lhs.fieldID < rhs.fieldID : a < b
        }
    }

    static func needsRepair(_ item: ComponentJSON, in client: ComponentClient) -> Bool {
        // Existing account placeholders show the exact affected connection.
        if client.accountIssue(for: item) != nil { return false }
        guard item.flag("enabled"), !client.pagePresentation(item).needsReview else { return true }
        guard let connector = client.bindings.first(where: {
            $0["id"] == item["connector"] && $0["installation"] == item["installation"] && $0.text("kind") == "connector"
        }), let package = client.members.first(where: { $0["id"] == item["installation"] }) else { return false }
        let issue = CenterAreaStatus.storageIssue(connector, package: package, client: client)
        return issue == .missingStorage || issue == .resource
    }
}
