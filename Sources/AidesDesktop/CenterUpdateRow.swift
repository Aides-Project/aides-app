import AidesCore
import SwiftUI

/// No cached rows and no pending actions can mean an unsupported server,
/// never checked, an expired snapshot, or a failed check.
struct CenterCheckSummary {
    let installations: [ComponentJSON]
    let rows: [ComponentJSON]
    let pending: Int
    let supported: Bool
    let checkedAt: Date?
    let failure: String?
    let checking: Bool
    var verified = true

    var retry: Bool { failure != nil || rows.contains { $0.text("status") == "unavailable" } }
    var allCurrent: Bool {
        guard supported, verified, !checking, !retry, pending == 0, checkedAt != nil, !installations.isEmpty,
              installations.count == rows.count else { return false }
        let lookup = Dictionary(grouping: rows) { $0.text("installation") }
        return installations.allSatisfy { item in
            guard item.canJoinArea, !item.fieldID.isEmpty, let matches = lookup[item.fieldID], matches.count == 1,
                  let row = matches.first, ["current", "installed"].contains(row.text("status")),
                  !row.text("version").isEmpty, row["version"] == item["manifest"]?["version"],
                  !row.text("digest").isEmpty, row["digest"] == item["digest"] else { return false }
            return true
        }
    }

    var symbol: String {
        if retry { return "exclamationmark.circle" }
        return allCurrent ? "checkmark.circle" : "arrow.up.circle"
    }

    var title: String {
        if checking { return ccText("Checking for updates…", "正在检查更新…") }
        if installations.isEmpty { return ccText("No official components eligible for updates", "没有支持更新的官方组件") }
        if pending > 0 {
            return ccText(pending == 1 ? "1 component update available" : "\(pending) component updates available",
                          "有 \(pending) 个组件可更新")
        }
        if !supported { return ccText("Update check unavailable", "无法检查更新") }
        if retry { return ccText("Could not check all components", "未能检查全部组件") }
        if allCurrent { return ccText("All eligible official components are up to date", "所有支持更新的官方组件均为最新版本") }
        if rows.isEmpty { return ccText("No recent check", "暂无检查记录") }
        return ccText("Some results need attention", "部分组件需进一步确认")
    }

    var detail: String {
        if checking || installations.isEmpty { return "" }
        if !supported { return ccText("Update the App Server to check all components.", "请更新工作区服务器以检查全部组件。") }
        if let failure { return failure }
        if retry { return ccText("Some checks failed. Try again.", "部分检查失败，请重试。") }
        return ""
    }

    var timeLabel: String? {
        guard !checking, supported, !installations.isEmpty, let checkedAt else { return nil }
        return ccText("Last checked ", "上次检查 ") + checkedAt.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
    }
}

struct CenterUpdateRow: View {
    let item: CenterItem
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @ViewState private var release: (Key, CenterDetailRelease?)?

    private struct Key: Equatable {
        let epoch: UUID
        let locale, digest, copy: String
    }

    private var key: Key {
        Key(epoch: model.client.epoch, locale: model.locale, digest: item.entry?.text("digest") ?? "",
            copy: item.copy?["detail"]?.text("sha256") ?? "")
    }

    private var policyLabel: String {
        let policy = switch item.installation?["updatePolicy"]?.stringValue {
        case "auto": L10n.text("Automatic")
        case "manual": L10n.text("Manual")
        case "notify": L10n.text("Notify")
        default: ccText("Policy unknown", "策略未知")
        }
        return ccText("Update policy", "更新策略") + "  " + policy
    }

    var body: some View {
        let request = key
        let review = item.requiresUpdateReview
        let changes = CenterUpdateImpact.comparison(package: item.installation, entry: item.entry)
        VStack(alignment: .leading, spacing: 0) {
            CenterRow(item: item, width: width, first: true,
                      subtitle: item.version + " → " + (item.entry?.text("version") ?? "—"),
                      compact: true, small: width <= 600,
                      actionLabel: review || changes == nil || changes?.isEmpty == false ? ccText("Review", "复核") : ccText("Update", "更新"),
                      action: { model.review(item) })
                .frame(minHeight: 72)
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: policyLabel).desktopUIFont(.callout)
                if let changes, !changes.isEmpty {
                    Label(ccText("Permissions or targets will change", "权限或目标将发生变化"),
                          systemImage: "exclamationmark.triangle")
                        .desktopUIFont(.body, weight: .medium).foregroundStyle(DesktopWarning())
                    ForEach(changes.visible, id: \.self) { line in
                        Text(verbatim: line).textSelection(.enabled)
                    }
                    DisclosureGroup(ccText("Operation details", "操作详情")) {
                        ForEach(changes.details, id: \.self) { line in
                            Text(verbatim: line).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                    }
                } else if changes == nil || review {
                    if changes == nil {
                        Text(ccText("Permission changes could not be verified.", "无法核实权限变化。"))
                            .foregroundStyle(DesktopWarning())
                    }
                    Button(ccText("Review operations and destinations", "核对操作权限和目标")) {
                        model.open(item, tab: .permissions)
                    }.desktopLink()
                }
                if let (loaded, notes) = release, loaded == request, let notes, !notes.changes.isEmpty {
                    if notes.language != model.locale {
                        Text(notes.language == "en" ? ccText("English original", "英文原文") : ccText("Chinese original", "中文原文"))
                            .desktopUIFont(.callout)
                    }
                    Text(verbatim: notes.changes).lineLimit(3)
                    Button(ccText("View full changelog", "查看完整更新日志")) {
                        model.open(item, tab: .history)
                    }.desktopLink()
                } else if release?.0 != request && item.copy != nil {
                    Text(ccText("Loading changes…", "正在载入更新说明…"))
                } else {
                    Text(ccText("No release notes for this version.", "此版本暂无更新说明。"))
                }
            }
            .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, width <= 600 ? 47 : 56).padding(.top, 5).padding(.bottom, 17)
            Divider()
        }
        .padding(.top, 10)
        .task(id: request) {
            guard let entry = item.entry, item.copy != nil else { release = (request, nil); return }
            let detail = await media.detail(for: entry)
            guard !Task.isCancelled, key == request else { return }
            let timeline = CenterDetailRelease.timeline(entry: entry, installation: item.installation, detail: detail)
            release = (request, timeline.first { $0.id == entry.text("version") })
        }
    }
}

extension CenterItem {
    /// A notice may predate the selection currently offered by the catalog.
    var requiresUpdateReview: Bool {
        guard needsUpdate, let entry, let update, update.text("status") == "review" else { return false }
        return update["version"] == entry["version"] && update["digest"] == entry["digest"]
    }
}

/// Compare only the operations projected in the signed catalog. This informs
/// the user before review and never decides whether replacement is allowed.
enum CenterUpdateImpact {
    private struct Capability: Equatable {
        let adapter: String
        let effects, availability, resources: [String]
        let connection, program, destination: String

        var summary: String {
            ([adapter] + ComponentImpact.labels(effects) + availability + resources +
                [connection, program, destination]).filter { !$0.isEmpty }.joined(separator: ccText(", ", "、"))
        }

        var impact: String {
            let external = destination.isEmpty && effects.contains("outbound")
                ? ccText("Check the destination during review", "请在复核时核对外发目标") : destination
            return (ComponentImpact.labels(effects) + resources + [connection, program, external])
                .filter { !$0.isEmpty }.joined(separator: ccText(", ", "、"))
        }
    }

    static func changes(package: ComponentJSON?, entry: ComponentJSON?) -> [String]? {
        comparison(package: package, entry: entry)?.details
    }

    struct Comparison {
        let visible, details: [String]
        var isEmpty: Bool { details.isEmpty }
    }

    static func comparison(package: ComponentJSON?, entry: ComponentJSON?) -> Comparison? {
        guard let package, !package.flag("invalid"), let connectors = package["connectors"]?.objectValue,
              let target = entry?["capabilities"]?.arrayValue else { return nil }
        var old = [String: Capability](), next = [String: Capability]()
        for (id, connector) in connectors {
            guard let operations = connector["operations"]?.arrayValue else { return nil }
            let resources = Set(connector.items("resources").map { $0.text("type") }).sorted()
            for op in operations {
                guard let execution = op["execution"], !op.fieldID.isEmpty else { return nil }
                let key = id + "." + op.fieldID
                let connection = op.text("connection")
                let origin = connector.items("connections").first { $0.fieldID == connection }?.text("origin")
                let host = URL(string: execution.text("url"))?.host
                old[key] = Capability(adapter: execution.text("adapter"), effects: op.strings("effects").sorted(),
                    availability: op.strings("availability").sorted(), resources: resources, connection: connection,
                    program: execution.text("program"), destination: host.map { "https://" + $0 } ?? origin ?? "")
            }
        }
        for op in target {
            let key = op.text("connector") + "." + op.text("operation")
            next[key] = Capability(adapter: op.text("adapter"), effects: op.strings("effects").sorted(),
                availability: op.strings("availability").sorted(), resources: op.strings("resources").sorted(),
                connection: op.text("connection"), program: op.text("program"), destination: op.text("destination"))
        }
        var seen = Set<String>()
        var visible = [String]()
        var details = [String]()
        for key in Set(old.keys).union(next.keys).sorted() where old[key] != next[key] {
            let original = old[key]?.impact ?? ccText("Not declared", "未声明")
            let proposed = next[key]?.impact ?? ccText("Removed", "已移除")
            if original != proposed {
                let change = original + " → " + proposed
                if seen.insert(change).inserted { visible.append(change) }
            }
            let before = old[key]?.summary ?? ccText("Not declared", "未声明")
            let after = next[key]?.summary ?? ccText("Removed", "已移除")
            let lines = [key, ccText("Current", "当前") + "  " + before, ccText("Proposed", "更新后") + "  " + after]
            details.append(lines.joined(separator: "\n"))
        }
        return Comparison(visible: visible, details: details)
    }
}
