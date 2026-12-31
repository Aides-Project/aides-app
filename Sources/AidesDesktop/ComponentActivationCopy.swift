import AidesCore
import Foundation

enum ComponentActivationCopy {
    static func reason(_ key: String) -> String {
        switch key {
        case "account": L10n.text("Connect an account and check its permissions.")
        case "device": L10n.text("Choose a device and check system access.")
        case "directory": L10n.text("Choose a working folder on the workspace host.")
        case "file": L10n.text("Choose files or folders and allow the required actions.")
        case "resource": L10n.text("Choose a source.")
        case "authorization": L10n.text("Review access to the selected source.")
        case "binding","connector": L10n.text("Select the source to use.")
        case "configuration": L10n.text("Complete the required settings.")
        case "dependency","operation": L10n.text("A required action or source is unavailable.")
        case "caller": L10n.text("No supported caller for this action.")
        case "removed": L10n.text("Removed earlier. Enable explicitly to add it again.")
        case "disabled": L10n.text("Off", id: "componentActivationCopy.off")
        case "expired": L10n.text("Access expired. Review the original source.")
        case "projectRestricted": L10n.text("This source is limited to specific projects.")
        case "datasetMigration","legacyDocuments": L10n.text("Review migration in Data first.")
        case "datasetMissing","datasetQuarantined","datasetConflict": L10n.text("Restore the original data in Data first.")
        case "datasetOwnership","datasetPermission": L10n.text("The selected data does not allow this action.")
        case "missingDataset": L10n.text("An empty collection is needed.")
        case "unreviewed": L10n.text("Review the recommended setup.")
        case "definitionChanged","permissionsChanged": L10n.text("Actions changed. Review individual permissions.")
        case "connectorChanged","connectorVersion","bindingChanged": L10n.text("The original source changed. Review it before reconnecting.")
        case "unavailable","definition": L10n.text("Unavailable on this host. Check support and permissions.")
        default: L10n.text("Review required")
        }
    }

    static func name(_ row: ComponentJSON, item: ComponentJSON) -> String {
        let kind = row.text("kind")
        let entry = item["manifest"]?.items(kind + "s").first { $0["id"] == row["entry"] }
        return entry.map { item.displayName(kind, $0) } ?? row.text("entry")
    }

    static func title(_ row: ComponentJSON, item: ComponentJSON) -> String {
        let kind = row.text("kind")
        let entry = item["manifest"]?.items(kind + "s").first { $0["id"] == row["entry"] }
        let label = L10n.lookup(kind == "view" ? "Page" : kind.capitalized)
        let name = entry.map { kind == "connector" ? item.sourceTitle($0) : item.displayName(kind, $0) } ?? row.text("entry")
        return name + L10n.text(" (\(label))")
    }

    static func effects(_ rows: [ComponentJSON]) -> String {
        let effects = Set(rows.flatMap { $0.items("options") }.filter { $0.flag("selected") }.flatMap { $0.strings("effects") })
        return ComponentImpact.labels(effects.sorted()).joined(separator: L10n.text(", ", id: "list.separator"))
    }

    static func unavailable(_ row: ComponentJSON, item: ComponentJSON) -> String {
        let choices = ComponentFeatureChoices(row: row, item: item)
        let names = choices.options.filter { $0.flag("selected") && !$0.flag("available") }.map(choices.label)
        return names.isEmpty ? "" : L10n.text("Unavailable actions") + "\n" + names.joined(separator: L10n.text(", ", id: "list.separator"))
    }

    static func status(_ row: ComponentJSON) -> String {
        if row.flag("shouldDisable") { return L10n.text("Turn off", id: "componentActivationCopy.turnOff") }
        if row.text("status") != "ready" { return reason(row.text("reason")) }
        if row.flag("unchanged") { return L10n.text("Keep") }
        if row["binding"] == nil { return L10n.text("Enable") }
        return L10n.text("Update in place")
    }

    @MainActor static func confirmation(_ rows: [ComponentJSON], item: ComponentJSON,
                                        workspace: Workspace, client: ComponentClient, source: ComponentJSON,
                                        pending: [ComponentJSON]?) -> String {
        let area = workspace.state.areas.first { $0.id == client.area }?.name ?? ""
        var lines = [area, workspace.componentHostName, item.componentName,
                     client.bindingSource(source, workspace: workspace), effects(rows.filter { !$0.flag("unchanged") })]
        if let notice = ComponentActivationReceiptImpact.notice(preview: rows, item: item, client: client, pending: pending) {
            lines.append(notice)
        }
        for row in rows where !row.flag("unchanged") {
            lines.append(title(row, item: item))
            lines.append(status(row))
            if row.text("kind") == "connector" {
                let choice = ComponentFeatureChoices(row: row, item: item)
                let selected = Set(row.strings("operations"))
                lines.append(choice.options.filter { selected.contains($0.fieldID) }.map(choice.label)
                    .joined(separator: L10n.text(", ", id: "list.separator")))
                lines.append(contentsOf: choice.targets(for: selected))
                if let notice = ComponentActivationRuleImpact.notice(row, item: item, client: client) {
                    lines.append(notice)
                }
            }
            lines.append(unavailable(row, item: item))
            for resource in row.items("resources") {
                lines.append((resource.flag("create") ? L10n.text("New") : L10n.text("Use")) + " " + resource.fieldName)
            }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
