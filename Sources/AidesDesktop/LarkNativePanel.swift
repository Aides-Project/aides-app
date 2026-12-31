import AidesCore
import Foundation
import SwiftUI

/// Local, paired and approval-pickup paths share the same result and lease.
/// A fresh request gets a new selection ID even for a page with identical IDs.
struct LarkNativePanel: View {
    let access: LarkNativeAccess
    let selection: LarkSelection
    let language: AppLanguage
    let perform: (LarkRequest) -> Void

    @ViewState private var selected = ""
    @ViewState private var proposedFilter: String?
    private var filter: String { proposedFilter ?? selection.appliedFilter }
    private var filterBinding: Binding<String> {
        Binding(get:{ filter },set:{ value in
            selected = ""
            proposedFilter = value
        })
    }
    private var filterChanged: Bool { filter != selection.appliedFilter }
    @ViewState private var composing = false
    @ViewState private var creating = false

    private var row: ComponentJSON? { selection.rows.first { $0.fieldID == selected } }
    private var region: String {
        access.source == "feishu" ? L10n.text("Feishu (Mainland China)", language: language)
            : L10n.text("Lark (International)", language: language)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:region).desktopUIFont(.headline)
            NativePanelFact(L10n.text("Account", id: "component.forms.account", language: language), access.accountLabel)
            if composing {
                NativePanelFact(L10n.text("Folder", language: language), access.resource)
            } else {
                DisclosureGroup(L10n.text("Source details", language: language)) {
                    NativePanelFact(L10n.text("Account ID", language: language), access.accountID)
                    NativePanelFact(L10n.text("Folder", language: language), access.resource)
                }.textSelection(.enabled)
            }
            metadata
            if selection.ready {
                if composing {
                    LarkWriteEditor(selection:selection,row:row,creating:creating,language:language,
                                    perform:perform,cancel:{ composing = false })
                } else {
                    if filterChanged {
                        Text(L10n.text("Apply your filter or restore the original value before editing.", language: language))
                            .foregroundStyle(DesktopSecondary())
                    } else {
                        pagination
                    }
                    if selection.operation == "blocks" { document }
                    else if selection.operation == "records" { records }
                    else if !selection.rows.isEmpty { navigate }
                }
            } else if LarkNativeAccess.writes.contains(selection.operation) {
                if selection.verified {
                    Label(L10n.text("Verified by reading back the change", language: language),systemImage:"checkmark.circle")
                    Text(verbatim:selection.result.fieldID)
                } else {
                    Text(L10n.text("Check the original before trying again. The change could not be verified.", language: language))
                        .foregroundStyle(DesktopWarning())
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
    }

    @ViewBuilder private var metadata: some View {
        let result = selection.result
        let path = ["file","table","view","field"].compactMap { key -> String? in
            guard let id = selection.input[key]?.stringValue, !id.isEmpty else { return nil }
            let name = result.text(key + "Name")
            return name.isEmpty ? id : name + " (" + id + ")"
        }
        if !path.isEmpty { Text(verbatim:path.joined(separator:" › ")) }
        if !result.text("revision").isEmpty {
            NativePanelFact(L10n.text("Document", language: language), result.text("document"))
            NativePanelFact(L10n.text("Revision", id: "component.lark.revision", language: language), result.text("revision"))
        }
        let state = switch result.text("status") {
        case "empty": L10n.text("No matches on this page", language: language)
        case "partial": L10n.text("Partial results", language: language)
        case "offline": L10n.text("Offline. Reconnect and search again.", language: language)
        case "rateLimited":
            if let seconds = result["retryAfter"]?.intValue {
                L10n.plural("component.lark.retryAfter", count: seconds, language: language)
            } else {
                L10n.text("Rate limited. Retry after \(result["retryAfter"]?.printable ?? "—") seconds.",
                    id: "component.lark.retryAfterUnavailable", language: language)
            }
        default: ""
        }
        if !state.isEmpty { Text(verbatim: state).desktopUIFont(.callout) }
        NativePanelFact(L10n.text("As of", id: "component.forms.asOf", language: language), result.text("asOf"))
    }

    @ViewBuilder private var pagination: some View {
        let previous = selection.turn(to:selection.page - 1)
        let next = selection.turn(to:selection.page + 1)
        if previous != nil || next != nil {
            NativePanelActions {
                if let previous { send(previous,L10n.text("Previous", id: "component.forms.previousPage", language: language)) }
                Text(verbatim:L10n.text("Page \(selection.page.formatted(.number.locale(language.resolved.locale)))",
                    id: "component.forms.page", language: language))
                if let next { send(next,L10n.text("Next", id: "component.forms.nextPage", language: language)) }
            }
        }
    }

    @ViewBuilder private var navigate: some View {
        let title = switch selection.operation {
        case "search": L10n.text("Document or Base", language: language)
        case "tables": L10n.text("Table", id: "component.lark.table", language: language)
        case "views": L10n.text("View", id: "component.lark.view", language: language)
        default: L10n.text("Field", id: "component.lark.field", language: language)
        }
        picker(title,selection.rows)
        if let row, let route = selection.open(row) {
            let name = switch route.operation {
            case "blocks": L10n.text("Read document blocks", language: language)
            case "tables": L10n.text("Load tables", language: language)
            case "views": L10n.text("Load views", language: language)
            case "fields": L10n.text("Load visible fields", language: language)
            default: L10n.text("Read records", language: language)
            }
            send(route,name)
        }
    }

    private func picker(_ title: String, _ rows: [ComponentJSON]) -> some View {
        DesktopPicker(title, selection: $selected, options: [
            DesktopOption("", L10n.text("Choose…", id: "component.forms.chooseOption", language: language))
        ] + rows.map { DesktopOption($0.fieldID, $0.text("title"), detail: $0.fieldID) })
        .accessibilityIdentifier("lark-select-" + selection.operation)
    }

    @ViewBuilder private func send(_ route: LarkRequest, _ title: String) -> some View {
        if access.allowed.contains(route.operation) {
            Button(title) { perform(route) }.accessibilityIdentifier("lark-" + route.operation)
        } else {
            Text(L10n.text("Enable this action for the selected account and area to continue.", language: language))
                .foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private var document: some View {
        if !selection.input.text("block").isEmpty { Text(verbatim:selection.input.text("block")) }
        TextField(L10n.text("Block ID", language: language),text:filterBinding).desktopInput()
        if let focus = selection.filter(filter) {
            send(focus,filter.isEmpty ? L10n.text("Read from the start", language: language)
                : L10n.text("Locate block", language: language))
        }
        if access.allowed.contains("append") {
            Button(L10n.text("Append a paragraph…", language: language)) { composing = true }
                .disabled(filterChanged)
        } else {
            Text(L10n.text("Read-only document", language: language)).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private var records: some View {
        if let reload = selection.reloadFields() { send(reload,L10n.text("Choose another field", language: language)) }
        if selection.currentSchema, let column = selection.column {
            if !selection.input.text("query").isEmpty {
                NativePanelFact(L10n.text("Filter", id: "component.lark.filter", language: language), selection.input.text("query"))
            }
            TextField(L10n.text("Filter by title or cell", language: language),text:filterBinding).desktopInput()
            if let search = selection.filter(filter) {
                send(search,filter.isEmpty ? L10n.text("Clear filter and reload", language: language)
                    : L10n.text("Apply filter", language: language))
            }
            if column.editable && !filterChanged {
                if access.allowed.contains("create") {
                    Button(L10n.text("New record…",
                        id: "component.lark.newRecord", language: language)) { selected = ""; creating = true; composing = true }
                }
                let editable = selection.rows.filter(selection.editable)
                if access.allowed.contains("update"), !editable.isEmpty {
                    picker(L10n.text("Record to edit", language: language),editable)
                    if let row, selection.editable(row) {
                        Text(verbatim:row.text("before"))
                        Button(L10n.text("Edit this cell…", language: language)) { creating = false; composing = true }
                    }
                } else if !access.allowed.contains("update") {
                    Text(L10n.text("To edit cells, enable updates for this account and area.", language: language))
                        .foregroundStyle(DesktopSecondary())
                } else if !selection.rows.isEmpty {
                    Text(L10n.text("No editable records on this page.", language: language)).foregroundStyle(DesktopSecondary())
                }
            } else if !column.editable {
                Text(L10n.text("Read-only field", language: language)).foregroundStyle(DesktopSecondary())
            }
        } else {
            Text(L10n.text("The field or view changed. Reload the fields and select again.", language: language))
                .foregroundStyle(DesktopWarning())
        }
    }
}
