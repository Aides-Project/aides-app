/// The native form and the host must agree even when a second, unrelated
/// permission would otherwise make the account usable. Never expand a grant.
extension ComponentServiceSource {
    package func missingTokenScopes(_ selected: Set<String>) -> Set<String> {
        guard method == "token", !selected.isEmpty else { return [] }
        let required: Set<String>
        switch id {
        case "stripe": required = selected.contains("allocations.read") ? ["invoices.read"] : []
        case "trello": required = ["read"]
        case "discord", "telegram": required = ["bot.receive"]
        default: return []
        }
        return required.subtracting(selected)
    }
}
