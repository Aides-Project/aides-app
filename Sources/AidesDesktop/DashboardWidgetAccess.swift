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
            client.members.contains(where: { $0.canJoinArea && $0["id"] == row["installation"] })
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
        return missingStorage(connector, package: package, client: client)
    }

    static func missingStorage(_ connector: ComponentJSON, package: ComponentJSON, client: ComponentClient) -> Bool {
        guard let definition = package["connectors"]?[connector.text("entry")],
              connector.flag("enabled"), connector.text("kind") == "connector" else { return false }
        let selected = Set(connector.strings("operations"))
        let active = definition.items("operations").filter { selected.contains($0.fieldID) }
        let slots = active.compactMap { operation -> String? in
            guard let execution = operation["execution"], execution.text("adapter") == "storage" else { return nil }
            return execution["slot"]?.stringValue
        }
        guard !slots.isEmpty else { return false }
        return slots.contains { slot in
            let id = connector["slots"]?[slot]?["dataset"]?.stringValue ?? connector["dataset"]?.stringValue
            return !client.datasets.contains { $0.fieldID == id && !$0.flag("quarantined") }
        }
    }
}
