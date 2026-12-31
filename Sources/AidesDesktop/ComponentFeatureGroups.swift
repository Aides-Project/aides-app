import AidesCore
import SwiftUI

/// A preview supplies state, never order. Keep each reviewed row intact:
/// capability checks compare it with the original host response, and edits
/// must retain the selection of any operations hidden by a search.
struct ComponentFeatureGrouping {
    struct Group: Identifiable {
        let kind: String
        let title: String
        fileprivate(set) var rows: [ComponentJSON]

        var id: String { kind }

        /// Only a service limit inherited from exactly the same dependencies
        /// can move to the group heading. Per-row recovery actions stay inline.
        func sharedServiceIssue(in summary: ComponentCapabilitySummary?) -> String? {
            guard kind != "connector", rows.count > 1, let summary, let first = rows.first,
                  let limit = summary.group(for: first), limit.id == "approval" || limit.id == "serviceUnavailable",
                  !first.strings("dependencies").isEmpty, rows.allSatisfy({
                      $0["dependencies"] == first["dependencies"] && $0["connector"] == first["connector"]
                          && $0.text("reason") == "dependency" && $0.strings("limited").isEmpty
                          && summary.group(for: $0)?.id == limit.id
                  }) else { return nil }
            return limit.title
        }

        fileprivate static func title(for kind: String) -> String? {
            switch kind {
            case "connector": ccText("Connectors", "连接器")
            case "skill": ccText("Skills", "技能")
            case "view": ccText("Views", "视图")
            case "widget": ccText("Widgets", "小组件")
            default: nil
            }
        }
    }

    let groups: [Group]
    let hasUnsupportedRows: Bool
    let emptyMessage: String?

    init(item: ComponentJSON, rows: [ComponentJSON]?, query: String) {
        let entries = ComponentSettingsEntry.list(in: item)
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = rows.map { Dictionary(grouping: $0, by: \.activationKey) }
        var unsupported = rows.map { $0.count != entries.count } ?? false
        var seen = Set<String>()
        var visible = [Group]()
        for entry in entries {
            let id = entry.definition.fieldID
            let key = entry.kind + ":" + id
            guard !id.isEmpty, seen.insert(key).inserted else {
                unsupported = true
                continue
            }
            let row: ComponentJSON
            if let preview {
                guard let matches = preview[key], matches.count == 1, let match = matches.first else {
                    unsupported = true
                    continue
                }
                row = match
            } else {
                // Legacy/manual setup may have no preview. Only supply the
                // declaration; configured state comes from actual bindings.
                var fields: [String: ComponentJSON] = ["kind": .string(entry.kind), "entry": .string(id)]
                if entry.kind == "connector" {
                    fields["options"] = .array(item["connectors"]?[id]?.items("operations") ?? [])
                }
                row = .object(fields)
            }
            let choices = ComponentFeatureChoices(row: row, item: item)
            let ids = choices.options.map(\.fieldID)
            guard !ids.contains(""), Set(ids).count == ids.count else {
                unsupported = true
                continue
            }
            guard choices.visible(search) else { continue }
            // ComponentSettingsEntry.list already orders the four kinds.
            if visible.last?.kind == entry.kind {
                visible[visible.count - 1].rows.append(row)
            } else if let title = Group.title(for: entry.kind) {
                visible.append(Group(kind: entry.kind, title: title, rows: [row]))
            } else {
                unsupported = true
            }
        }
        groups = visible
        hasUnsupportedRows = unsupported
        if !groups.isEmpty || unsupported {
            emptyMessage = nil
        } else if entries.isEmpty {
            emptyMessage = ccText("No features to configure.", "没有需要配置的功能。")
        } else {
            emptyMessage = ccText("No matching features", "没有匹配的功能")
        }
    }
}

extension ComponentFeatureChoices {
    /// Resolve order within this connector only. The host may omit options
    /// pending source selection. Never synthesize a switch in that case.
    func visibleOptions(_ query: String) -> [ComponentJSON] {
        let matches = filtered(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard matches.count > 1, let source = item["connectors"]?[row.text("entry")] else { return matches }
        let positions = Dictionary(source.items("operations").enumerated().map { ($1.fieldID, $0) },
                                   uniquingKeysWith: { first, _ in first })
        return matches.sorted { positions[$0.fieldID, default: .max] < positions[$1.fieldID, default: .max] }
    }
}

/// A single Form child owns all separators, including transitions between
/// kinds. Individual connector rows add the same rule between operations.
struct ComponentFeatureGroups<Content: View>: View {
    let item: ComponentJSON
    let rows: [ComponentJSON]?
    let query: String
    var summary: ComponentCapabilitySummary?
    @ViewBuilder let content: (ComponentJSON, Bool) -> Content

    var body: some View {
        let projection = ComponentFeatureGrouping(item: item, rows: rows, query: query)
        VStack(alignment: .leading, spacing: 0) {
            if projection.hasUnsupportedRows {
                Text(verbatim: ccText("Some features could not be verified. Reload or update Aides on both devices.",
                                      "部分功能无法核实。请重新载入或更新两端的 Aides。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .padding(.bottom, projection.groups.isEmpty ? 0 : 12)
            }
            if let message = projection.emptyMessage {
                Text(verbatim: message).foregroundStyle(DesktopSecondary())
            }
            ForEach(projection.groups) { group in
                if group.id != projection.groups.first?.id {
                    ComponentSettingSeparator(betweenGroups: true)
                }
                let issue = group.sharedServiceIssue(in: summary)
                VStack(alignment: .leading, spacing: 4) {
                    DesktopSectionHeader(group.title)
                        .accessibilityIdentifier("activation-group-" + group.kind)
                    if let issue { ComponentSettingText(issue, .detail) }
                }
                .padding(.bottom, 12)
                ForEach(group.rows, id: \.activationKey) { row in
                    if row.activationKey != group.rows.first?.activationKey {
                        ComponentSettingSeparator()
                    }
                    content(row, issue != nil).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(item.fieldID + ":" + item.text("generation"))
    }
}
