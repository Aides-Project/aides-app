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
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !grant.items("projects").isEmpty {
                Text(ccText("Restricted to selected projects", "仅限所选项目"))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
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
        let selections = grant["fileSelections"]?.objectValue?.count ?? 0
        if selected > 0 || selections > 0 || grant["directoryName"] != nil {
            lines.append(ccText("Selected resources · ", "已选资源 · ") + String(max(selected, selections, 1)))
        }
        let device = grant["apple"]?["device"] ?? grant["directoryTarget"]
        if let target = device?.stringValue.flatMap(UUID.init(uuidString:)) ?? client.systemTarget(for: grant)?.device {
            lines.append(ccText("Target device · ", "目标设备 · ") + workspace.deviceLabel(target))
        } else if selections > 0 || grant["directoryName"] != nil {
            lines.append(ccText("Target device · Not reported by the host", "目标设备 · 主机未提供信息"))
        }
        if let seconds = grant["expires"]?.intValue {
            let date = Date(timeIntervalSince1970: Double(seconds))
            lines.append(ccText("Expires · ", "到期时间 · ") + date.formatted(date: .abbreviated, time: .shortened))
        }
        return lines.joined(separator: "\n")
    }
}
