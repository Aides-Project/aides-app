import AidesCore
import Foundation

/// A rule pins the entire source version, not just the operation it runs.
/// Even adding an unrelated operation invalidates the old authorization.
@MainActor
enum ComponentActivationRuleImpact {
    static func notice(_ row: ComponentJSON, item: ComponentJSON, client: ComponentClient) -> String? {
        notice(row, item: item, areaBindings: client.bindings, rules: client.catalog?["rules"]?.arrayValue)
    }

    static func notice(_ row: ComponentJSON, item: ComponentJSON, areaBindings: [ComponentJSON],
                       rules: [ComponentJSON]?) -> String? {
        guard row.text("kind") == "connector", let id = row["binding"]?.stringValue, !id.isEmpty,
              row.flag("shouldDisable") || (row.text("status") == "ready" && !row.flag("unchanged"))
        else { return nil }
        guard !item.fieldID.isEmpty, row["version"]?.intValue != nil,
              areaBindings.contains(where: {
                  $0.fieldID == id && $0["version"] == row["version"] && $0["installation"] == item["id"] &&
                  $0.activationKey == row.activationKey && $0.strings("projects").isEmpty
              }), let rules else { return unknown }
        let linked = rules.filter { $0.text("binding") == id && $0.text("status") != "revoked" }
        let affected = linked.filter { $0["bindingVersion"] == row["version"] }
        var lines = [String]()
        if !affected.isEmpty {
            lines.append(ccText("After saving, these automations will need approval again before they can run.",
                                "保存后，以下自动化的原授权将失效，需重新核准才能运行。"))
            let names = Dictionary(grouping: rules, by: \.fieldName)
            lines += affected.map {
                AreaCollection.distinct($0.fieldName, id: $0.fieldID, matches: names[$0.fieldName] ?? [])
            }.sorted()
        }
        if linked.contains(where: { $0["bindingVersion"]?.intValue == nil }) { lines.append(unknown) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static var unknown: String {
        ccText("Couldn’t verify all affected automations. Those using this source will need approval again.",
               "未能核实全部受影响的自动化。使用此来源的自动化将需要重新核准。")
    }
}
