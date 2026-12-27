import AidesCore
import SwiftUI

/// Describe the frozen grant, never the mutable website copy or an account
/// belonging to a newer connector. Do not show raw selectors, paths, URLs,
/// approval payloads, or credential identifiers.
struct CenterGrant: View {
    let client: ComponentClient
    let package: ComponentJSON
    let grant: ComponentJSON
    let pending: [ComponentJSON]?
    @Environment(CenterModel.self) private var model

    private var status: CenterAreaStatus {
        guard client.areaEnabled else { return .paused }
        guard package.canJoinArea else { return .unavailable }
        return CenterAreaStatus.bindingStatus(grant, package: package, client: client, pending: pending)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SettingsActions {
                Text(verbatim: client.entryTitle(grant)).desktopUIFont(.body, weight: .medium)
                Text(verbatim: status.label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if grant.text("kind") == "connector" {
                let detail = Self.details(grant, package: package, client: client,
                                          workspace: model.workspace, includeOperations: false)
                if !detail.isEmpty {
                    Text(verbatim: detail).desktopUIFont(.callout)
                        .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                }
                let operations = Self.operations(grant, package: package, client: client)
                if !operations.isEmpty {
                    DisclosureGroup(ccText("Configured actions", "已配置的操作")) {
                        Text(verbatim: operations).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
                    }.desktopUIFont(.callout)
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
        .accessibilityElement(children: .contain)
    }

    private static func operations(_ grant: ComponentJSON, package: ComponentJSON, client: ComponentClient) -> String {
        guard client.bindings.contains(grant), grant.text("installation") == package.fieldID,
              CenterAreaStatus.current(package, in: client) != nil else { return "" }
        let connector = package["connectors"]?[grant.text("entry")]
        return grant.strings("operations").map { key in
            guard let op = connector?.items("operations").first(where: { $0.fieldID == key }) else { return key }
            let effects = ComponentImpact.labels(op.strings("effects"))
            return [op.fieldName, effects.joined(separator: ccText(", ", "、"))]
                .filter { !$0.isEmpty }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    static func details(_ grant: ComponentJSON, package: ComponentJSON, client: ComponentClient,
                        workspace: Workspace, includeOperations: Bool = true) -> String {
        guard grant.text("kind") == "connector", grant.text("installation") == package.fieldID,
              client.bindings.contains(grant), CenterAreaStatus.current(package, in: client) != nil else { return "" }
        var lines: [String] = []
        if let id = grant["connection"]?.stringValue {
            let account = client.connections.first {
                $0.fieldID == id && $0["installation"] == grant["installation"] && $0["entry"] == grant["entry"]
            }
            let label = account.map { client.accountLabel($0) } ?? L10n.text("Unavailable")
            lines.append(ccText("Account  ", "账户  ") + label)
            if let issue = client.accountIssue(for: grant) { lines.append(issue.reason) }
        }
        let connector = package["connectors"]?[grant.text("entry")]
        let selectedActions = Set(grant.strings("operations"))
        let definitions = connector?.items("operations").filter { selectedActions.contains($0.fieldID) } ?? []
        var seen = Set<String>()
        let effects = ComponentImpact.labels(definitions.flatMap { $0.strings("effects") })
            .filter { seen.insert($0).inserted }
        if !effects.isEmpty {
            lines.append(ccText("Configured access  ", "已配置权限  ") + effects.joined(separator: ccText(", ", "、")))
        }
        if definitions.count != selectedActions.count {
            lines.append(ccText("Some configured actions could not be verified.", "部分已配置操作无法核实。"))
        }
        if includeOperations {
            let detail = operations(grant, package: package, client: client)
            if !detail.isEmpty { lines.append(detail) }
        }
        let ids = CenterAreaStatus.datasets(grant)
        let datasets = client.datasets.filter { ids.contains($0.fieldID) }.map(\.fieldName)
        if !datasets.isEmpty {
            lines.append(ccText("Datasets  ", "数据集  ") + datasets.joined(separator: ccText(", ", "、")))
        }
        let selected = grant.strings("resources").count
        if selected > 0 {
            lines.append(ccText("Selected resources  ", "已选资源  ") + String(selected))
        }
        let unknown = ccText("Not reported by the host", "主机未提供信息")
        let device = grant["apple"]?["device"] ?? grant["directoryTarget"]
        if let target = device?.stringValue.flatMap(UUID.init(uuidString:)) ?? client.systemTarget(for: grant)?.device {
            lines.append(ccText("Target device  ", "目标设备  ") + workspace.deviceLabel(target))
        } else if grant["directoryName"] != nil {
            lines.append(ccText("Target device  ", "目标设备  ") + unknown)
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
            lines.append(label + "  " + (target.map { workspace.deviceLabel($0) } ?? unknown))
            if !actions.isEmpty { lines.append(actions.joined(separator: ccText(", ", "、"))) }
        }
        if let seconds = grant["expires"]?.intValue {
            let date = Date(timeIntervalSince1970: Double(seconds))
            lines.append(ccText("Expires  ", "到期时间  ") + date.formatted(date: .abbreviated, time: .shortened))
        }
        return lines.joined(separator: "\n")
    }
}
