import AidesCore
import Foundation

/// Only the host can attest a service profile. Project its single read grant
/// into the native picker without exposing a free-form resource or API field.
struct StandardOAuthBinding {
    let entry: String
    let operation: String
    let origin: String
    let installation: String

    init?(connector: ComponentJSON?, entry: String, installation: String) {
        guard let connector, connector.items("connections").count == 1,
              let connection = connector.items("connections").first, connection.fieldID == entry,
              connection.text("origin").hasPrefix("https://"), connector.items("operations").count == 1,
              let op = connector.items("operations").first, !op.fieldID.isEmpty,
              let execution = op["execution"], execution.text("adapter") == "host",
              execution["version"] == .number(1), execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == "oauth." + entry,
              op.text("connection") == entry, op.strings("availability") == ["view"],
              op.strings("resources") == ["service"], Set(op.strings("effects")) == ["read","outbound"]
        else { return nil }
        self.entry = entry
        self.installation = installation
        operation = op.fieldID
        origin = connection.text("origin")
    }

    func accepts(_ account: ComponentJSON) -> Bool {
        account.text("installation") == installation && account.text("entry") == entry &&
        account.text("declaration") == entry && account.text("origin") == origin &&
        account.text("method") == "oauth" && account.strings("scopes") == ["read"] &&
        UUID(uuidString:account.fieldID) != nil
    }

    func valid(_ binding: ComponentJSON, account: ComponentJSON?) -> Bool {
        guard let account, accepts(account) else { return false }
        return binding.text("connection") == account.fieldID && binding.text("entry") == entry &&
            binding.text("installation") == installation && binding.strings("operations") == [operation] &&
            !binding.flag("eligible")
    }

    func selecting(_ id: String, in binding: ComponentJSON) -> ComponentJSON {
        guard binding.text("connection") != id else { return binding }
        return binding.updating("connection",id.isEmpty ? nil : .string(id))
            .updating("operations",.array([])).updating("eligible",.bool(false))
            .updating("resources",.array(id.isEmpty ? [] : [.string(entry)]))
    }
}
