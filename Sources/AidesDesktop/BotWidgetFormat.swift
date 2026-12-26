import AidesCore
import Foundation

extension ComponentClient {
    func isBotWidget(_ binding: ComponentJSON) -> Bool {
        binding.text("kind") == "widget" && installations.contains {
            $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "bot-channels"
        }
    }

    /// A frozen page and a local count still require an active display grant.
    /// The server independently checks the request and filters send visibility.
    func canShowBotWidget(_ binding: ComponentJSON, online: Bool, visible: Bool) -> Bool {
        let name = binding.text("entry")
        guard online, visible, areaEnabled, project == nil, isBotWidget(binding),
              let current = try? visibleWidget(matching: binding),
              let package = members.first(where: { $0["id"] == current["installation"] }), package.canJoinArea,
              package["manifest"]?.items("widgets").first(where: { $0.fieldID == name })?.strings("requires") == ["connector:" + name],
              let connector = bindings.first(where: { $0["id"] == current["connector"] }),
              connector.text("entry") == name, connector.strings("resources").contains(name),
              connector.strings("operations").contains("status"),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              connector["resourcePurposes"] == nil || connector["resourcePurposes"]?.strings(name).contains("display") == true,
              let account = connections.first(where: { $0["id"] == connector["connection"] }),
              account.text("declaration") == name, account.text("method") == "token",
              account.strings("scopes").contains("bot.receive"), account.strings("serviceOperations").contains("status"),
              let definition = package["connectors"]?[name],
              definition["purposeUses"]?.strings("status").contains("display") == true,
              let op = definition.items("operations").first(where: { $0.fieldID == "status" }),
              ComponentMessages.isBotWidgetStatus(op, profile: name) else { return false }
        return true
    }
}

enum BotWidgetFormat {
    static func source(_ page: ComponentPage, profile: String) -> ComponentJSON? {
        guard page.content["presentationVersion"] == .number(4), page.content.text("target") == profile,
              page.content.items("actions").isEmpty, page.sources.count == 1, let source = page.sources.first,
              source.fieldID == "status", source.text("operation") == "status",
              source["input"] == .object(["resource": .string(profile)]) else { return nil }
        return source
    }

    /// Normalize only the display copy. PageColumn keeps its ISO-only dateTime
    /// contract, native local time zone, locale and null placeholder.
    static func projection(_ value: ComponentJSON, copy: ComponentCopy) -> ComponentJSON? {
        guard value.objectValue?.count == 5, let status = value["status"]?.stringValue,
              ComponentMessages.botWidgetStates.contains(status),
              let pending = value["pending"]?.intValue, pending >= 0,
              let unknown = value["unknown"]?.intValue, unknown >= 0,
              value["gap"]?.boolValue != nil, let updated = value["updated"]?.intValue,
              (0...253_402_300_799).contains(updated) else { return nil } // Through 9999-12-31 UTC.
        let stamp = updated == 0 ? ComponentJSON.null : .string(Date(timeIntervalSince1970: Double(updated)).ISO8601Format())
        return value.updating("updated", stamp)
            .updating("status", .string(copy.message("ui.status." + status) ?? status))
    }
}
