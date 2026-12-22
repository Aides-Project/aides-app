import AidesCore
import Foundation

extension PresentationEditor {
    func nonempty(_ state: ComponentJSON) -> Bool {
        keys.contains { !state.text($0).isEmpty }
    }

    func newEntry(_ state: ComponentJSON) -> ComponentJSON {
        keys.reduce(state) { $0.updating($1,.string("")) }.updating(show,.bool(true))
    }

    private func selected(_ state: ComponentJSON, data: [String:ComponentJSON]) -> String? {
        guard let selection, !state.text(selection.id).isEmpty else { return nil }
        let items = ComponentPage.rows(data[selection.source]).filter { $0[selection.key] == state[selection.id] }
        guard items.count == 1, let value = items.first?[selection.field]?.stringValue, !value.isEmpty else { return nil }
        return value
    }

    /// Called only by native input bindings, never by a page refresh or a row reset.
    func edit(_ proposed: ComponentJSON, after old: ComponentJSON, data: [String:ComponentJSON]) -> ComponentJSON {
        var next = proposed
        if let selection {
            if next[selection.id] != old[selection.id], let value = selected(next,data:data) {
                next = next.updating(selection.target,.string(value))
            } else if next[selection.id] != old[selection.id] || next[selection.target] != old[selection.target] {
                next = next.updating(selection.id,.string(""))
            }
        }
        if let append, proposed[append.target] != old[append.target] {
            next = next.updating(append.labels,.string(""))
        }
        return next
    }

    func matchesSelection(_ action: ComponentJSON, state: ComponentJSON, data: [String:ComponentJSON]) -> Bool {
        guard let selection, action["input"]?[selection.id] == .string("$state." + selection.id) else { return true }
        guard let value = selected(state,data:data) else { return false }
        return state[selection.target] == .string(value)
    }

    /// Build a replacement first. Missing fields, stale revisions and partial
    /// responses must not erase even one part of the current draft.
    func applying(_ action: String, output: ComponentJSON, to state: ComponentJSON,
                  data: [String:ComponentJSON]) throws -> ComponentJSON {
        let invalid = ComponentPage.Invalid.missingValue
        var next = state
        if fill.contains(action) {
            guard ["ok","success","verified"].contains(output.text("status")) else { throw invalid }
            next = newEntry(state)
            for field in fields {
                guard let value = output[field]?.stringValue else { throw invalid }
                next = next.updating(field,.string(value))
            }
            if let selection, let value = selected(state,data:data), next[selection.target] == .string(value) {
                next = next.updating(selection.id,state[selection.id])
            }
        }
        if let version, action == version.open || action == version.action {
            guard action == version.open || output.text("status") == "verified" else { throw invalid }
            for key in version.fields {
                guard !output.text(key).isEmpty else { throw invalid }
                next = next.updating(key,output[key])
            }
        }
        if let append, action == append.action {
            let token = output.text(append.field), name = output.text(append.label)
            guard output.text("status") == "verified", !name.isEmpty, !token.isEmpty, !token.contains(",") else { throw invalid }
            func adding(_ key: String, _ value: String, separator: String) -> ComponentJSON {
                .string([state.text(key),value].filter { !$0.isEmpty }.joined(separator:separator))
            }
            next = next.updating(append.target,adding(append.target,token,separator:","))
                .updating(append.labels,adding(append.labels,name,separator:", ")).updating(show,.bool(true))
        }
        return next
    }

    /// Only a full verified save can feed a form-level continuation. A row's
    /// inspection, a template, or a reopened revision is not such a receipt.
    func saved(_ action: ComponentJSON?, result: ComponentJSON?) -> Bool {
        guard let action, result?.text("status") == "verified", !fill.contains(action.fieldID),
              action.fieldID != version?.action, action.fieldID != append?.action,
              action["input"]?.objectValue?.count == fields.count else { return false }
        return fields.allSatisfy { action["input"]?[$0] == .string("$state." + $0) }
    }

    func canUse(_ action: ComponentJSON, row: ComponentJSON, previous: ComponentJSON?,
                result: ComponentJSON?, state: ComponentJSON, data: [String:ComponentJSON]) -> Bool {
        guard matchesSelection(action,state:state,data:data) else { return false }
        if ComponentActionForm.ready(action,result:nil) { return true }
        if row == .null { return saved(previous,result:result) }
        return previous.map { !fill.contains($0.fieldID) && $0.fieldID != append?.action } == true
    }
}

extension ComponentActionForm {
    mutating func purge(_ source: String, on page: ComponentPage, inbox: Bool) {
        // Preserve only an independently verified save. The primary account
        // grant owns the editor, including text that originated in a message.
        if inbox && source == "inbox", let editor = page.editor {
            fields = editor.newEntry(fields).updating(editor.show,.bool(false))
        } else if inbox, let editor = page.editor, let actionID, result?.text("status") == "verified",
                  submittedRow == .null, actionID == editor.version?.action || editor.saved(page.action(actionID),result:result) {
            return
        }
        result = nil
    }
}
