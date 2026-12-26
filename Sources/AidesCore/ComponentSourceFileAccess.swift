/// Pure file-action intersection shared by the source picker and the host.
/// The host supplies only durable, resource-matched grants after redemption.
package struct ComponentSourceFileAccess: Equatable, Sendable {
    package let actions: Set<String>
    package let singleFile: Bool
    package let metric: Bool
    package let create: Bool

    package init(actions: Set<String>, singleFile: Bool, metric: Bool, create: Bool) {
        self.actions = actions
        self.singleFile = singleFile
        self.metric = metric
        self.create = create
    }

    package func permits(_ operation: ComponentJSON) -> Bool {
        let read = actions.contains("read")
        if ComponentCellMetric.supports(operation) { return metric && actions == ["metric"] }
        let execution = operation["execution"]
        if execution?["capability"] == .string("format") {
            return read || (execution?["action"] == .string("transform") && create)
        }
        if execution?["capability"] != .string("file") { return read }
        let action = execution?["action"]?.stringValue ?? ""
        switch action {
        case "list": return actions.contains("list") || singleFile || create
        case "create": return create
        case "update", "delete": return actions.contains(action)
        case "move": return actions.contains("move") && create
        case "read" where execution?["profile"]?["id"] == .string("receipt"): return create || read
        default: return read
        }
    }
}
