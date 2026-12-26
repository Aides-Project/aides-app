import AidesCore
import SwiftUI

/// Describe the frozen grant, never the mutable website copy or an account
/// belonging to a newer connector. Do not show raw selectors, paths, URLs,
/// approval payloads, or credential identifiers.
struct CenterGrant: View {
    let client: ComponentClient
    let package: ComponentJSON
    let grant: ComponentJSON
    let pending: [ComponentJSON]
    @Environment(CenterModel.self) private var model

    private var status: CenterAreaStatus {
        guard client.areaEnabled else { return .paused }
        guard package.canJoinArea else { return .unavailable }
        return CenterAreaStatus.bindingStatus(grant, package: package, client: client, pending: pending)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title + " · " + status.label)
                .desktopUIFont(.body, weight: .medium)
            if grant.text("kind") == "connector" {
                let detail = Self.details(grant, package: package, client: client, workspace: model.workspace)
                if !detail.isEmpty {
                    Text(verbatim: detail).desktopUIFont(.callout)
                        .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !grant.items("projects").isEmpty {
                Text(ccText("Restricted to selected projects", "仅限所选项目"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if grant.flag("eligible") {
                Text(L10n.text("Eligible for cloud approval")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if grant.text("kind") == "skill" && grant.flag("manual") {
                Text(L10n.text("Manual only")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        .padding(.leading, 32)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        let kind = grant.text("kind")
        let label = L10n.lookup(kind == "view" ? "Page" : kind.capitalized)
        let name = client.entryTitle(grant, localized: false)
        return [label, name].joined(separator: " · ")
    }

    static func details(_ grant: ComponentJSON, package: ComponentJSON, client: ComponentClient, workspace: Workspace) -> String {
        guard grant.text("kind") == "connector", grant.text("installation") == package.fieldID,
              client.bindings.contains(grant), CenterAreaStatus.current(package, in: client) != nil else { return "" }
        var lines: [String] = []
        if let id = grant["connection"]?.stringValue {
            let account = client.connections.first {
                $0.fieldID == id && $0["installation"] == grant["installation"] && $0["entry"] == grant["entry"]
            }
            var label = account.map { client.accountLabel($0) } ?? L10n.text("Unavailable")
            if let issue = client.accountIssue(for: grant) { label += " · " + issue.reason }
            lines.append(ccText("Account · ", "账户 · ") + label)
        }
        let connector = package["connectors"]?[grant.text("entry")]
        let actions = grant.strings("operations").map { key in
            guard let op = connector?.items("operations").first(where: { $0.fieldID == key }) else { return key }
            let effects = ComponentImpact.labels(op.strings("effects"))
            return ([op.fieldName] + effects).joined(separator: " · ")
        }
        if !actions.isEmpty {
            lines.append(ccText("Configured operations · ", "已配置操作 · ") + actions.joined(separator: ", "))
        }
        let ids = CenterAreaStatus.datasets(grant)
        let datasets = client.datasets.filter { ids.contains($0.fieldID) }.map(\.fieldName)
        if !datasets.isEmpty {
            lines.append(ccText("Datasets · ", "数据集 · ") + datasets.joined(separator: ", "))
        }
        let selected = grant.strings("resources").count
        if selected > 0 {
            lines.append(ccText("Selected resources · ", "已选资源 · ") + String(selected))
        }
        let unknown = ccText("Not reported by the host", "主机未提供信息")
        let device = grant["apple"]?["device"] ?? grant["directoryTarget"]
        if let target = device?.stringValue.flatMap(UUID.init(uuidString:)) ?? client.systemTarget(for: grant)?.device {
            lines.append(ccText("Target device · ", "目标设备 · ") + workspace.deviceLabel(target))
        } else if grant["directoryName"] != nil {
            lines.append(ccText("Target device · ", "目标设备 · ") + unknown)
        }
        for role in ["source", "output"] {
            guard let selected = grant["fileSelections"]?[role] else { continue }
            let target = client.catalog?["fileTargets"]?[grant.fieldID]?[role]?.stringValue.flatMap(UUID.init(uuidString:))
            let label = role == "source" ? ccText("Source device", "来源设备") : ccText("Output device", "保存设备")
            let actions = selected.strings("actions").map { action in
                switch action {
                case "list": ccText("List", "列出")
                case "move": ccText("Move", "移动")
                case "metric": ccText("Read a metric", "读取指标")
                case "transfer": ccText("Transfer", "传输")
                default: ComponentImpact.labels([action]).joined()
                }
            }
            lines.append(([label, target.map { workspace.deviceLabel($0) } ?? unknown] + actions).joined(separator: " · "))
        }
        if let seconds = grant["expires"]?.intValue {
            let date = Date(timeIntervalSince1970: Double(seconds))
            lines.append(ccText("Expires · ", "到期时间 · ") + date.formatted(date: .abbreviated, time: .shortened))
        }
        return lines.joined(separator: "\n")
    }
}
