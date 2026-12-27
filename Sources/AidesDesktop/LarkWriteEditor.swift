import AidesCore
import Foundation
import SwiftUI

/// Drafts and previews are never copied to declarative state, logs or disk.
struct LarkWriteEditor: View {
    let selection: LarkSelection
    let row: ComponentJSON?
    let creating: Bool
    let chinese: Bool
    let perform: (LarkRequest) -> Void
    let cancel: () -> Void

    @ViewState private var value = ""
    @ViewState private var date = Date.now
    @ViewState private var preview: LarkRequest?

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var paragraph: Bool { selection.operation == "blocks" }
    private var input: String { selection.column?.type == "5" ? String(Int(date.timeIntervalSince1970 * 1000)) : value }
    private var change: LarkRequest? {
        paragraph ? selection.append(value) : selection.change(row,creating:creating,value:input)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            let title = paragraph ? label("Append one paragraph","追加一个段落") :
                creating ? label("Create one record","新增一条记录") : label("Update one cell","修改一个单元格")
            Text(title).desktopUIFont(.headline)
            if let row {
                Text(verbatim: row.text("title"))
                NativePanelFact(label("Record ID","记录 ID"), row.fieldID)
                Text(label("Before","修改前")).desktopUIFont(.callout)
                Text(verbatim:row.text("before"))
            }
            if let preview, preview == change {
                Text(label("After","修改后")).desktopUIFont(.callout)
                Text(verbatim:selection.column?.display(input) ?? input)
                if selection.column?.type == "5" { Text(date.formatted(date:.long,time:.complete)) }
                Text(label("Collaborators can see the change. Notifications or automations may run.",
                           "协作者可见此次变更，可能触发通知或自动化。"))
                if !paragraph {
                    Text(label("Only this field will be sent. Another edit can occur between verification and saving.",
                               "仅发送此字段。核验后到保存前仍可能发生并发编辑。"))
                }
                Text(label("If the receipt is missing, check the original before submitting again.",
                           "若未收到回执，重新提交前请先核对原件。")).foregroundStyle(DesktopSecondary())
                Button(label("Submit for approval","提交审批")) {
                    guard self.preview == preview, change == preview else { return }
                    self.preview = nil
                    perform(preview)
                }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("lark-submit")
                Button(label("Back to editing","返回编辑")) { self.preview = nil }
            } else {
                editor
                if change == nil && !value.isEmpty {
                    if paragraph {
                        Text(label("Enter a single nonblank paragraph of up to 4,000 bytes.",
                                   "请输入一段非空白的单行文字，最多 4000 字节。")).foregroundStyle(DesktopWarning())
                    } else if let row, selection.column?.display(input) == row.text("before") {
                        Text(label("The value hasn’t changed.", "值未更改。")).foregroundStyle(DesktopSecondary())
                    } else {
                        Text(label("Check the value and field format.", "请检查输入值和字段格式。")).foregroundStyle(DesktopWarning())
                    }
                }
                Button(label("Preview change","预览变更")) { preview = change }
                    .buttonStyle(.desktopFlatProminent).disabled(change == nil).accessibilityIdentifier("lark-preview")
            }
            Button(label("Cancel","取消"),role:.cancel,action:cancel)
        }
        .privacySensitive()
    }

    @ViewBuilder private var editor: some View {
        switch selection.column?.type {
        case "3":
            DesktopPicker(label("Option","选项"), selection: $value, options: [
                DesktopOption("", label("Choose…","请选择…"))
            ] + (selection.column?.options ?? []).map { DesktopOption($0.id, $0.name) })
        case "4":
            Text(label("Select all desired options. This replaces the previous selection.",
                       "请勾选所有需要的选项，本次会替换原有选择。"))
            ScrollView {
                LazyVStack(alignment:.leading) {
                    ForEach(selection.column?.options ?? []) { option in
                        Toggle(isOn:choice(option.id)) { Text(verbatim:option.name) }
                    }
                }
            }.frame(height:150)
        case "5":
            DatePicker(label("Date and time","日期与时间"),selection:$date)
        case "7":
            DesktopPicker(label("Checkbox","复选框"), selection: $value, options: [
                .init("", label("Choose…","请选择…")),
                .init("true", label("Checked","已勾选")),
                .init("false", label("Unchecked","未勾选"))
            ])
        case "11":
            Toggle(label("Assign to this signed-in account","指定当前登录账号"),
                   isOn:Binding(get:{ value == "me" },set:{ value = $0 ? "me" : "" }))
        case "2":
            TextField(label("Number (use a decimal point)","数字（小数点用 .）"),text:$value).desktopInput()
        default:
            TextField(paragraph ? label("One paragraph","输入一个段落") : label("New value","新值"),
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
