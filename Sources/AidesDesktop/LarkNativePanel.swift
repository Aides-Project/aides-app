import AidesCore
import Foundation
import SwiftUI

/// Local, paired and approval-pickup paths share the same result and lease.
/// A fresh request gets a new selection ID even for a page with identical IDs.
struct LarkNativePanel: View {
    let access: LarkNativeAccess
    let selection: LarkSelection
    let chinese: Bool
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

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var row: ComponentJSON? { selection.rows.first { $0.fieldID == selected } }
    private var region: String {
        access.source == "feishu" ? label("Feishu · Mainland China","飞书 · 中国大陆") : label("Lark · International","Lark · 国际版")
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:region).desktopUIFont(.headline)
            Text(verbatim:access.accountLabel).desktopUIFont(.callout)
            Text(verbatim:access.resource).desktopUIFont(.callout).foregroundStyle(.secondary)
            metadata
            if selection.ready {
                if composing {
                    LarkWriteEditor(selection:selection,row:row,creating:creating,chinese:chinese,
                                    perform:perform,cancel:{ composing = false })
                } else {
                    if filterChanged {
                        Text(label("Apply your filter or restore the original value before editing.",
                                   "请先应用筛选条件或恢复原值，再进行编辑。")).foregroundStyle(.secondary)
                    } else {
                        pagination
                    }
                    if selection.operation == "blocks" { document }
                    else if selection.operation == "records" { records }
                    else if !selection.rows.isEmpty { navigate }
                }
            } else if LarkNativeAccess.writes.contains(selection.operation) {
                if selection.verified {
                    Label(label("Verified by reading back the change","已回读并核实变更"),systemImage:"checkmark.circle")
                    Text(verbatim:selection.result.fieldID)
                } else {
                    Text(label("Check the original before trying again. The change could not be verified.",
                               "无法核实变更，请先在原件中对账，再决定是否重新操作。")).foregroundStyle(DesktopWarning())
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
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
            Text(verbatim:result.text("document") + " · " + label("Revision ","修订 ") + result.text("revision"))
        }
        let state = switch result.text("status") {
        case "empty": label("No matches on this page","本页没有匹配项")
        case "partial": label("Partial results","部分结果")
        case "offline": label("Offline. Reconnect and search again.","离线，请重新连接后检索。")
        case "rateLimited":
            label("Rate limited. Retry in seconds","已限流。请在以下秒数后重试") + " · " + (result["retryAfter"]?.printable ?? "—")
        default: label("As of","更新时间")
        }
        Text(verbatim:state + " · " + result.text("asOf")).desktopUIFont(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var pagination: some View {
        let previous = selection.turn(to:selection.page - 1)
        let next = selection.turn(to:selection.page + 1)
        if previous != nil || next != nil {
            HStack {
                if let previous { send(previous,label("Previous","上一页")) }
                Text(verbatim:label("Page ","第 ") + String(selection.page) + label(""," 页"))
                if let next { send(next,label("Next","下一页")) }
            }
        }
    }

    @ViewBuilder private var navigate: some View {
        let title = switch selection.operation {
        case "search": label("Document or Base","文档或多维表格")
        case "tables": label("Table","数据表")
        case "views": label("View","视图")
        default: label("Field","字段")
        }
        picker(title,selection.rows)
        if let row, let route = selection.open(row) {
            let name = switch route.operation {
            case "blocks": label("Read document blocks","阅读文档块")
            case "tables": label("Load tables","读取数据表")
            case "views": label("Load views","读取视图")
            case "fields": label("Load visible fields","读取可见字段")
            default: label("Read records","读取记录")
            }
            send(route,name)
        }
    }

    private func picker(_ title: String, _ rows: [ComponentJSON]) -> some View {
        Picker(title,selection:$selected) {
            Text(label("Choose…","请选择…")).tag("")
            ForEach(rows.indices,id:\.self) { index in
                let item = rows[index]
                Text(verbatim:item.text("title") + " · " + item.fieldID).tag(item.fieldID)
            }
        }
        .accessibilityIdentifier("lark-select-" + selection.operation)
    }

    @ViewBuilder private func send(_ route: LarkRequest, _ title: String) -> some View {
        if access.allowed.contains(route.operation) {
            Button(title) { perform(route) }.accessibilityIdentifier("lark-" + route.operation)
        } else {
            Text(label("Enable this action for the selected account and area to continue.",
                       "请在当前账号和领域中启用此操作后继续。")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var document: some View {
        if !selection.input.text("block").isEmpty { Text(verbatim:selection.input.text("block")) }
        TextField(label("Block ID","文档块 ID"),text:filterBinding).textFieldStyle(.roundedBorder)
        if let focus = selection.filter(filter) {
            send(focus,filter.isEmpty ? label("Read from the start","从头阅读") : label("Locate block","定位文档块"))
        }
        if access.allowed.contains("append") {
            Button(label("Append a paragraph…","追加段落…")) { composing = true }
                .disabled(filterChanged)
        } else {
            Text(label("Read-only document","文档只读")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var records: some View {
        if let reload = selection.reloadFields() { send(reload,label("Choose another field","重新选择字段")) }
        if selection.currentSchema, let column = selection.column {
            if !selection.input.text("query").isEmpty {
                Text(verbatim:label("Filter · ","筛选 · ") + selection.input.text("query"))
            }
            TextField(label("Filter by title or cell","按标题或单元格筛选"),text:filterBinding).textFieldStyle(.roundedBorder)
            if let search = selection.filter(filter) {
                send(search,filter.isEmpty ? label("Clear filter and reload","清除筛选并刷新") : label("Apply filter","应用筛选"))
            }
            if column.editable && !filterChanged {
                if access.allowed.contains("create") {
                    Button(label("New record…","新增记录…")) { selected = ""; creating = true; composing = true }
                }
                let editable = selection.rows.filter(selection.editable)
                if access.allowed.contains("update"), !editable.isEmpty {
                    picker(label("Record to edit","要修改的记录"),editable)
                    if let row, selection.editable(row) {
                        Text(verbatim:row.text("before"))
                        Button(label("Edit this cell…","修改此单元格…")) { creating = false; composing = true }
                    }
                } else {
                    Text(label("No editable records on this page.","本页无可修改记录。")).foregroundStyle(.secondary)
                }
            } else if !column.editable {
                Text(label("Read-only field","字段只读")).foregroundStyle(.secondary)
            }
        } else {
            Text(label("The field or view changed. Reload the fields and select again.",
                       "字段或视图已变化，请重新读取并选择字段。")).foregroundStyle(DesktopWarning())
        }
    }
}
