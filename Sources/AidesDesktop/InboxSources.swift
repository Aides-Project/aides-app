import AidesCore

/// The v4 inbox and standalone writers share the same data-source contract.
/// Opening a disclosure may only start these fixed reads, never an action or
/// a query composed from the user's draft, selected row or search text.
struct InboxSources {
    let available: Set<String>
    let directory: ComponentJSON?

    init(page: ComponentPage, account: InboxAccount) {
        let sources = page.sources.filter { source in
            let id = source.fieldID
            guard source.text("operation") == id, account.operations.contains(id) else { return false }
            switch id {
            case "inbox": return InboxAccount.accepts(page)
            case "folders", "localdrafts", "identities": return source["input"] == .object([:])
            case "filelist": return source["input"] == .object(["resource":.string("attachments")])
            default: return false
            }
        }
        available = Set(sources.map(\.fieldID))
        directory = account.operations.contains(InboxAttachmentAction.save.rawValue)
            ? sources.first { $0.fieldID == "filelist" } : nil
    }

    /// An explicitly continued reply must verify its sender before the editor opens.
    /// Ordinary SMTP pages stay idle until the user opens a form.
    func initial(on page: ComponentPage, fields: ComponentJSON, continuing: Bool) -> Set<String> {
        if continuing { return available.intersection(["identities"]) }
        return visible(on:page,fields:fields).intersection(["inbox"])
    }

    /// A hidden ancestor also hides all its descendants. The native batch
    /// editor replaces the page and needs only the Move destination choices.
    func visible(on page: ComponentPage, fields: ComponentJSON, review: InboxReview? = nil) -> Set<String> {
        if let review {
            let moving = review.action.map { $0.fieldID == "move" } ?? review.actions.contains { $0.fieldID == "move" }
            return moving ? available.intersection(["folders"]) : []
        }
        var visible = Set<String>()
        func collect(_ nodes: [ComponentJSON]) {
            for node in nodes where node["visibleWhen"] == nil || fields.flag(node.text("visibleWhen")) {
                if let source = node["source"]?.stringValue, available.contains(source) { visible.insert(source) }
                collect(node.items("children"))
            }
        }
        collect(page.controls)
        return visible
    }
}
