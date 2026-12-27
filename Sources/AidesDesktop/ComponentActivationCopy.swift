import AidesCore
import Foundation

enum ComponentActivationCopy {
    static func reason(_ key: String) -> String {
        switch key {
        case "account": ccText("Connect an account and check its permissions.", "连接账户并核对权限。")
        case "device": ccText("Choose a device and check system access.", "选择设备并核对系统授权。")
        case "directory": ccText("Choose a working folder on the workspace host.", "在工作区主机上选择工作目录。")
        case "file": ccText("Choose files or folders and allow the required actions.", "选择文件或文件夹并允许所需操作。")
        case "resource": ccText("Choose a source.", "选择来源。")
        case "authorization": ccText("Review access to the selected source.", "复核所选来源的权限。")
        case "binding","connector": ccText("Select the source to use.", "请选择要使用的来源。")
        case "configuration": ccText("Complete the required settings.", "请补齐必填设置。")
        case "dependency","operation": ccText("A required action or source is unavailable.", "缺少必需的操作或来源。")
        case "caller": ccText("No supported caller for this action.", "此操作没有可用的调用方。")
        case "removed": ccText("Removed earlier. Enable explicitly to add it again.", "此前已移除，需明确开启才能重新加入。")
        case "disabled": ccText("Off", "已关闭")
        case "expired": ccText("Access expired. Review the original source.", "授权已过期，请复核原来源。")
        case "projectRestricted": ccText("This source is limited to specific projects.", "此来源仅供指定项目使用。")
        case "datasetMigration","legacyDocuments": ccText("Review migration in Data first.", "请先在「数据」中复核迁移。")
        case "datasetMissing","datasetQuarantined","datasetConflict": ccText("Restore the original data in Data first.", "请先在「数据」中恢复原数据。")
        case "datasetOwnership","datasetPermission": ccText("The selected data does not allow this action.", "所选数据未授权此操作。")
        case "missingDataset": ccText("An empty collection is needed.", "需新建一个空集合。")
        case "unreviewed": ccText("Review the recommended setup.", "请复核推荐设置。")
        case "definitionChanged","permissionsChanged": ccText("Actions changed. Review individual permissions.", "操作已变化，请逐项复核权限。")
        case "connectorChanged","connectorVersion","bindingChanged": ccText("The original source changed. Review it before reconnecting.", "原来源已变化，请复核后再连接。")
        case "unavailable","definition": ccText("Unavailable on this host. Check support and permissions.", "本主机暂不可用，请检查支持情况和权限。")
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
        return name + ccText(" (" + label + ")", "（" + label + "）")
    }

    static func effects(_ rows: [ComponentJSON]) -> String {
        let effects = Set(rows.flatMap { $0.items("options") }.filter { $0.flag("selected") }.flatMap { $0.strings("effects") })
        return ComponentImpact.labels(effects.sorted()).joined(separator: ccText(", ", "、"))
    }

    static func unavailable(_ row: ComponentJSON, item: ComponentJSON) -> String {
        let choices = ComponentFeatureChoices(row: row, item: item)
        let names = choices.options.filter { $0.flag("selected") && !$0.flag("available") }.map(choices.label)
        return names.isEmpty ? "" : ccText("Unavailable actions", "不可用操作") + "\n" + names.joined(separator: ccText(", ", "、"))
    }

    static func status(_ row: ComponentJSON) -> String {
        if row.flag("shouldDisable") { return ccText("Turn off", "将关闭") }
        if row.text("status") != "ready" { return reason(row.text("reason")) }
        if row.flag("unchanged") { return ccText("Keep", "保留") }
        if row["binding"] == nil { return ccText("Enable", "启用") }
        return ccText("Update in place", "原地更新")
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
                    .joined(separator: ccText(", ", "、")))
                lines.append(contentsOf: choice.targets(for: selected))
                if let notice = ComponentActivationRuleImpact.notice(row, item: item, client: client) {
                    lines.append(notice)
                }
            }
            lines.append(unavailable(row, item: item))
            for resource in row.items("resources") {
                lines.append((resource.flag("create") ? ccText("New", "新建") : ccText("Use", "使用")) + " " + resource.fieldName)
            }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
