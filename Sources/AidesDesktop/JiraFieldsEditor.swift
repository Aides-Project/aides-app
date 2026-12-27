import AidesCore
import SwiftUI

struct JiraScreenEditor: View {
    let screen: JiraFields
    let chinese: Bool
    let account: String
    let submit: (ComponentJSON) -> Void
    let cancel: () -> Void

    @ViewState private var title = ""
    @ViewState private var values = [String:String]()
    @ViewState private var review: ComponentJSON?

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var input: ComponentJSON? { screen.submission(title: title, values: values) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(screen.issue == nil ? label("Create Jira issue", "新建 Jira 问题") :
                    label("Change Jira status", "转换 Jira 状态")).desktopUIFont(.headline)
            NativePanelFact(label("Account","账号"), account)
            NativePanelFact(label("Site","站点"), screen.target.site)
            NativePanelFact(label("Project","项目"), screen.target.project)
            DisclosureGroup(label("Resource details","资源详情")) {
                NativePanelFact(label("Resource","资源"), screen.target.resource)
                if let issue = screen.issue { NativePanelFact(label("Issue ID","问题 ID"), issue.id) }
            }.textSelection(.enabled)
            if let issue = screen.issue {
                Text(verbatim: issue.label)
                NativePanelFact(label("Transition","转换操作"), screen.choice.label)
                Text(verbatim: issue.state + " → " + screen.to)
                    .desktopUIFont(.body, weight: .medium)
            } else {
                Text(verbatim: screen.choice.label)
                let summary = label("Summary (required)", "摘要（必填）")
                Text(summary).desktopUIFont(.callout)
                if review == nil {
                    TextField(summary, text: $title, prompt: Text(label("Up to 255 characters", "最多 255 个字符")))
                        .desktopInput()
                        .accessibilityIdentifier("jira-summary")
                    if !title.isEmpty && !JiraFields.validSummary(title) {
                        Text(label("Enter one nonblank line of up to 255 characters (1,024 bytes).",
                                   "摘要须为非空白的单行文字，最多 255 个字符（1024 字节）。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                } else { Text(verbatim: title) }
            }
            if let review {
                preview(review)
            } else {
                fields
            }
            Button(label("Discard form", "放弃表单"), role: .cancel, action: cancel)
        }
        .buttonStyle(.desktopFlat)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(screen.fields) { field in
                JiraFieldInput(field: field, chinese: chinese, value: Binding(
                    get: { values[field.id] ?? "" },
                    set: { values[field.id] = $0.isEmpty ? nil : $0 }
                ))
            }
            if screen.fields.contains(where: { $0.kind == .unsupported && $0.required }) {
                Text(label("Complete this form in Jira. A required field needs the original screen.",
                           "有必填字段需要使用原始界面，请在 Jira 中完成。")).foregroundStyle(DesktopWarning())
            } else {
                if input == nil, screen.issue != nil || JiraFields.validSummary(title),
                   screen.fields.allSatisfy({ $0.accepts(values[$0.id] ?? "") }) {
                    Text(label("Shorten the entries. All fields including IDs must fit in 4,096 characters.",
                               "请缩短字段内容。所有字段连同字段 ID 合计最多 4096 个字符。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                Button(label("Review changes", "预览变更")) { review = input }
                    .buttonStyle(.desktopFlatProminent).disabled(input == nil).accessibilityIdentifier("jira-preview")
            }
        }
    }

    private func preview(_ row: ComponentJSON) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(screen.fields) { field in
                if let value = values[field.id] {
                    Text(verbatim: field.caption).desktopUIFont(.callout, weight: .medium)
                    Text(verbatim: field.display(value))
                }
            }
            Text(label("Issue readers may see changes and unrestricted comments. Jira may notify collaborators. Someone else can edit the issue during approval. If the result is unclear, check Jira before retrying.",
                       "问题读者可见变更及未限制可见范围的评论。Jira 可能通知协作者。审批期间他人仍可修改问题。结果不明时，重试前请先在 Jira 核对。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            Button(screen.issue == nil ? label("Request issue creation", "申请新建问题") :
                    label("Request transition", "申请转换状态")) {
                guard review == row, input == row else { return }
                review = nil
                submit(row)
            }.buttonStyle(.desktopFlatProminent).disabled(input != row).accessibilityIdentifier("jira-submit")
            Button(label("Continue editing", "继续编辑")) { review = nil }
        }
    }
}

private extension JiraFields.Field {
    var caption: String { title == id ? title : title + " (" + id + ")" }
}

private struct JiraFieldInput: View {
    let field: JiraFields.Field
    let chinese: Bool
    @Binding var value: String

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var title: String {
        field.caption + (field.required ? label(" (required)", "（必填）") : label(" (optional)", "（可选）"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).desktopUIFont(.callout)
            switch field.kind {
            case .text:
                TextField(title, text: $value, prompt: Text(label("One line", "单行文本")))
                    .desktopInput().accessibilityLabel(title)
                if !value.isEmpty && !field.accepts(value) {
                    Text(label("Use one nonblank line of up to 4,096 bytes.", "请输入非空白的单行文字，最多 4096 字节。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            case .day:
                dayPicker
            case .option:
                DesktopPicker(title, selection: $value, options: [
                    DesktopOption("", label("Choose…", "请选择…"))
                ] + field.choices.map { DesktopOption($0.id, $0.title, detail: "#" + $0.id) }, showsLabel: false)
            case .options:
                ForEach(field.choices) { choice in
                    Toggle(choice.label, isOn: selection(choice.id)).toggleStyle(.checkbox)
                }
            case .unsupported:
                Text(label("Only available in Jira", "仅可在 Jira 中填写")).foregroundStyle(DesktopSecondary())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jira-field-" + field.id)
    }

    private var dayPicker: some View {
        VStack(alignment: .leading) {
            Toggle(label("Include date", "填写日期"), isOn: Binding(get: { !value.isEmpty }, set: { include in
                let local = TimeZone.current.secondsFromGMT()
                value = include ? JiraFields.Field.day(Date.now.addingTimeInterval(Double(local))) : ""
            })).toggleStyle(.checkbox).accessibilityLabel(title)
            if let date = JiraFields.Field.date(value) {
                DatePicker(title, selection: Binding(get: { date }, set: { value = JiraFields.Field.day($0) }),
                           displayedComponents: .date)
                    .labelsHidden().accessibilityLabel(title)
                    .environment(\.timeZone, .gmt)
                    .environment(\.calendar, Calendar(identifier: .gregorian))
                Text(verbatim: value).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func selection(_ id: String) -> Binding<Bool> {
        Binding(get: { value.components(separatedBy: ",").contains(id) }, set: { include in
            var selected = Set(value.components(separatedBy: ","))
            if include { selected.insert(id) } else { selected.remove(id) }
            value = field.choices.map(\.id).filter(selected.contains).joined(separator: ",")
        })
    }
}
