import AidesCore
import Foundation

/// Reading a detail must preserve the selected opaque row. A verified write
/// does the opposite: discard the stale row and keep only a standalone receipt.
enum CardDAVPage {
    static func applies(_ binding: ComponentJSON?, connector: ComponentJSON?) -> Bool {
        guard let binding, let connector else { return false }
        return binding.text("kind") == "view" && binding.text("entry") == "carddav"
            && binding["connector"] == connector["id"] && connector.text("entry") == "carddav"
    }

    static func changesSearch(_ proposed: ComponentJSON, from previous: ComponentJSON) -> Bool {
        ["resource","query","offset"].contains { key in
            if let value = proposed[key]?.stringValue, let old = previous[key]?.stringValue {
                return !value.utf8.elementsEqual(old.utf8)
            }
            return proposed[key] != previous[key]
        }
    }

    static func resetRow(_ fields: ComponentJSON, page: ComponentPage) -> ComponentJSON {
        let table = page.controls.first { $0.text("source") == "search" && $0.text("type") == "table" }
        return ComponentPage.reset(table?.items("children") ?? [], in: fields, defaults: page.content["state"])
    }

    enum Effect: Equatable {
        case keepRead
        case refresh(Receipt?)
    }

    struct Receipt: Equatable {
        let action: String
        var value: ComponentJSON { .object(["verified": .bool(true)]) }
    }

    static func received(_ form: inout ComponentActionForm, page: ComponentPage,
                         operation: ComponentJSON) -> Effect? {
        guard let id = form.actionID, let action = page.action(id),
              action.text("operation") == operation.fieldID,
              operation.text("connection") == "carddav",
              operation.strings("availability").contains("view"),
              let execution = operation["execution"], execution.text("adapter") == "host",
              execution.text("capability") == "service", execution["profile"]?.fieldID == "carddav"
        else { return nil }
        switch (execution.text("action"), operation.fieldID) {
        case ("read", "phones"), ("read", "emails"), ("read", "duplicates"):
            guard id == operation.fieldID else { return nil }
            return .keepRead
        case ("update", "update"), ("create", "create"):
            let verified = form.fields == form.submittedFields &&
                form.result == .object(["verified": .bool(true)]) &&
                page.resultNode(for: id)?.strings("fields") == ["verified"]
            form.clearSubmission()
            form.fields = resetRow(form.fields, page: page)
            return .refresh(verified ? Receipt(action: id) : nil)
        default:
            return nil
        }
    }

    /// The table resets on filter, collapse and a new search response. A reset
    /// without a newly selected contact must not consume the save receipt.
    static func clearOnSelection(_ row: ComponentJSON?, detached: ComponentJSON?) -> Bool {
        row != nil || detached == nil
    }
}
