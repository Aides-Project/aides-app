import AidesCore
import Foundation

/// The activity list references a page or widget. Editing its source can
/// retire the receipt even when the page itself has no proposed changes.
@MainActor
enum ComponentActivationReceiptImpact {
    static func notice(preview: [ComponentJSON], item: ComponentJSON, client: ComponentClient,
                       pending: [ComponentJSON]?) -> String? {
        notice(changes: changing(preview), item: item, client: client, pending: pending)
    }

    static func changing(_ preview: [ComponentJSON]) -> [ComponentJSON] {
        preview.filter { $0.flag("shouldDisable") || ($0.text("status") == "ready" && !$0.flag("unchanged")) }
    }

    static func notice(binding: ComponentJSON, item: ComponentJSON, client: ComponentClient,
                       pending: [ComponentJSON]?) -> String? {
        notice(changes: [binding.updating("binding", binding["id"])], item: item, client: client, pending: pending)
    }

    private static func notice(changes: [ComponentJSON], item: ComponentJSON, client: ComponentClient,
                               pending: [ComponentJSON]?) -> String? {
        guard client.project == nil, let area = client.area else { return nil }
        let pages = affected(changes: changes, item: item, area: area, bindings: client.bindings, pending: pending)
        guard !pages.isEmpty else { return nil }
        let names = pages.map { page in
            let nickname = page["widgetLayout"]?.text("name").trimmed ?? ""
            let name = nickname.isEmpty ? client.entryTitle(page) : nickname
            let kind = L10n.text(page.text("kind") == "widget" ? "Widget" : "Page")
            return name + ccText(" (" + kind + ")", "（" + kind + "）")
        }
        let list = Set(names).sorted().joined(separator: ccText(", ", "、"))
        return ccText("Check unconfirmed actions for \(list) in Area activity before continuing. Their status may no longer be visible after this change. Do not repeat these actions.",
                      "请先在领域活动中核对\(list)里尚未确认结果的操作。更改后可能无法再查看这些状态，请勿重复执行。")
    }

    static func affected(changes: [ComponentJSON], item: ComponentJSON, area: UUID,
                         bindings: [ComponentJSON], pending: [ComponentJSON]?) -> [ComponentJSON] {
        guard let pending, !item.fieldID.isEmpty else { return [] }
        let uncertain = pending.filter {
            $0.text("status") == "unknown" && !$0.flag("modelRunning") &&
            $0.text("area") == area.uuidString && $0["project"] == nil
        }
        guard !uncertain.isEmpty else { return [] }
        let current = bindings.filter {
            $0["installation"] == item["id"] && $0.text("area") == area.uuidString &&
            $0.items("projects").isEmpty && $0.flag("enabled") && !$0.fieldID.isEmpty && $0["version"]?.intValue != nil
        }
        let changed = current.filter { binding in
            changes.contains {
                $0["binding"] == binding["id"] && $0["version"] == binding["version"] && $0.activationKey == binding.activationKey
            }
        }
        return current.filter { page in
            guard ["view", "widget"].contains(page.text("kind")),
                  uncertain.contains(where: { $0["binding"] == page["id"] && $0["version"] == page["version"] })
            else { return false }
            return changed.contains { binding in
                binding["id"] == page["id"] || (binding.text("kind") == "connector" &&
                    page["connector"] == binding["id"] && page["connectorVersion"] == binding["version"])
            }
        }
    }
}
