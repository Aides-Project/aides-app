import AidesCore
import Foundation

/// Reserved actions have declarations for the host to validate, but no
/// declarative button may submit their version, placement or workflow fields.
enum ProjectNativeAction {
    static func reserved(profile: String, operation: String) -> Bool {
        switch profile {
        case "trello": ["placement", "move"].contains(operation)
        case "jira": ["types", "fields", "create", "transitions", "form", "transition"].contains(operation)
        default: false
        }
    }

    static func matches(_ action: ComponentJSON, keys: Set<String>) -> Bool {
        guard let input = action["input"]?.objectValue, Set(input.keys) == keys,
              action.fieldID == action.text("operation") else { return false }
        return input.allSatisfy { $0.value == .string("$state." + $0.key) }
    }

    /// Resolve once against the native selection. Never substitute private
    /// preview values into editable package state or interpret them as tokens.
    static func selected(_ action: ComponentJSON, row: ComponentJSON, fields: ComponentJSON) -> ComponentJSON? {
        guard let values = row.objectValue, values.values.allSatisfy({ $0.stringValue != nil }),
              !row.text("resource").isEmpty, row["resource"] == fields["resource"],
              matches(action, keys: Set(values.keys)) else { return nil }
        return action.updating("input", .object(Dictionary(uniqueKeysWithValues:
            values.keys.map { ($0, .string("$row." + $0)) })))
    }
}

extension ComponentClient {
    func projectGrant(_ action: ComponentJSON, binding: ComponentJSON, resource: String) -> Bool {
        let profile = binding.text("entry"), name = action.text("operation")
        guard ["asana", "trello", "jira"].contains(profile), !resource.isEmpty, action.fieldID == name,
              let op = nativeHostOperation(action, page: binding), op.text("connection") == profile,
              op.strings("availability").contains("view"),
              let execution = op["execution"], execution.text("capability") == "service",
              execution["profile"]?.fieldID == profile,
              let connector = bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.flag("enabled"), connector.text("entry") == profile,
              connector["installation"] == binding["installation"], connector["area"] == binding["area"],
              connector["version"] == binding["connectorVersion"], connector.strings("resources").contains(resource),
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              binding["configuration"]?["resource"].map({ $0 == .string(resource) }) ?? true,
              let account = connections.first(where: { $0["id"] == connector["connection"] }),
              account["installation"] == binding["installation"], account.text("entry") == profile,
              account.strings("serviceOperations").contains(name),
              let item = installations.first(where: { $0["id"] == binding["installation"] }),
              item["connectors"]?[profile]?["purposeUses"]?.strings(name).contains("display") == true
        else { return false }
        if let rules = connector["resourcePurposes"], rules != .null, !rules.strings(resource).contains("display") {
            return false
        }
        let effect = switch name {
        case "create", "comment": "create"
        case "move", "transition", "assign", "due", "complete", "reopen", "archive": "update"
        default: "read"
        }
        return execution.text("action") == effect
    }
}
