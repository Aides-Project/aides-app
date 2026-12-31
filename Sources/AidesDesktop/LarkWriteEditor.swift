import AidesCore
import Foundation
import SwiftUI

/// Drafts and previews are never copied to declarative state, logs or disk.
struct LarkWriteEditor: View {
    let selection: LarkSelection
    let row: ComponentJSON?
    let creating: Bool
    let language: AppLanguage
    let perform: (LarkRequest) -> Void
    let cancel: () -> Void

    @ViewState private var value = ""
    @ViewState private var date = Date.now
    @ViewState private var preview: LarkRequest?

    private var paragraph: Bool { selection.operation == "blocks" }
    private var input: String { selection.column?.type == "5" ? String(Int(date.timeIntervalSince1970 * 1000)) : value }
    private var change: LarkRequest? {
        paragraph ? selection.append(value) : selection.change(row,creating:creating,value:input)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            let title = paragraph ? L10n.text("Append one paragraph", language: language) :
                creating ? L10n.text("Create one record", id: "component.lark.createRecord", language: language)
                    : L10n.text("Update one cell", language: language)
            Text(title).desktopUIFont(.headline)
            if let row {
                Text(verbatim: row.text("title"))
                NativePanelFact(L10n.text("Record ID", language: language), row.fieldID)
                Text(L10n.text("Before", id: "component.lark.before", language: language)).desktopUIFont(.callout)
                Text(verbatim:row.text("before"))
            }
            if let preview, preview == change {
                Text(L10n.text("After", id: "component.lark.after", language: language)).desktopUIFont(.callout)
                Text(verbatim:selection.column?.display(input) ?? input)
                if selection.column?.type == "5" {
                    Text(date.formatted(Date.FormatStyle(date: .long, time: .complete, locale: language.resolved.locale)))
                }
                Text(L10n.text("Collaborators can see the change. Notifications or automations may run.", language: language))
                if !paragraph {
                    Text(L10n.text("Only this field will be sent. Another edit can occur between verification and saving.", language: language))
                }
                Text(L10n.text("If the receipt is missing, check the original before submitting again.", language: language))
                    .foregroundStyle(DesktopSecondary())
                Button(L10n.text("Submit for approval", language: language)) {
                    guard self.preview == preview, change == preview else { return }
                    self.preview = nil
                    perform(preview)
                }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("lark-submit")
                Button(L10n.text("Back to editing", language: language)) { self.preview = nil }
            } else {
                editor
                if change == nil && !value.isEmpty {
                    if paragraph {
                        Text(L10n.text("Enter a single nonblank paragraph of up to 4,000 bytes.", language: language))
                            .foregroundStyle(DesktopWarning())
                    } else if let row, selection.column?.display(input) == row.text("before") {
                        Text(L10n.text("The value hasn’t changed.", language: language)).foregroundStyle(DesktopSecondary())
                    } else {
                        Text(L10n.text("Check the value and field format.", language: language)).foregroundStyle(DesktopWarning())
                    }
                }
                Button(L10n.text("Preview change", language: language)) { preview = change }
                    .buttonStyle(.desktopFlatProminent).disabled(change == nil).accessibilityIdentifier("lark-preview")
            }
            Button(L10n.text("Cancel", language: language),role:.cancel,action:cancel)
        }
        .privacySensitive()
    }

    @ViewBuilder private var editor: some View {
        switch selection.column?.type {
        case "3":
            DesktopPicker(L10n.text("Option", id: "component.lark.option", language: language), selection: $value, options: [
                DesktopOption("", L10n.text("Choose…", id: "component.forms.chooseOption", language: language))
            ] + (selection.column?.options ?? []).map { DesktopOption($0.id, $0.name) })
        case "4":
            Text(L10n.text("Select all desired options. This replaces the previous selection.", language: language))
            ScrollView {
                LazyVStack(alignment:.leading) {
                    ForEach(selection.column?.options ?? []) { option in
                        Toggle(isOn:choice(option.id)) { Text(verbatim:option.name) }
                    }
                }
            }.frame(height:150)
        case "5":
            DatePicker(L10n.text("Date and time", language: language),selection:$date)
                .environment(\.locale, language.resolved.locale)
        case "7":
            DesktopPicker(L10n.text("Checkbox", id: "component.lark.checkbox", language: language), selection: $value, options: [
                .init("", L10n.text("Choose…", id: "component.forms.chooseOption", language: language)),
                .init("true", L10n.text("Checked", id: "component.lark.checked", language: language)),
                .init("false", L10n.text("Unchecked", id: "component.lark.unchecked", language: language))
            ])
        case "11":
            Toggle(L10n.text("Assign to this signed-in account", language: language),
                   isOn:Binding(get:{ value == "me" },set:{ value = $0 ? "me" : "" }))
        case "2":
            TextField(L10n.text("Number (use a decimal point)", language: language),text:$value).desktopInput()
        default:
            TextField(paragraph ? L10n.text("One paragraph", language: language)
                : L10n.text("New value", id: "component.lark.newValue", language: language),
                      text:$value,axis:.vertical).lineLimit(1...6).desktopInput(.multiline)
        }
    }

    private func choice(_ id: String) -> Binding<Bool> {
        Binding(get:{ value.components(separatedBy:",").contains(id) },set:{ checked in
            var ids = value.components(separatedBy:",").filter { !$0.isEmpty && $0 != id }
            if checked { ids.append(id) }
            value = ids.joined(separator:",")
        })
    }
}
