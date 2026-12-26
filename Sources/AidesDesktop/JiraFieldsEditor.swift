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
            Text(verbatim: account + " · " + screen.target.site)
            Text(verbatim: screen.target.project + " · " + screen.target.resource)
                .desktopUIFont(.callout).foregroundStyle(.secondary)
            if let issue = screen.issue {
                Text(verbatim: issue.label)
                Text(verbatim: issue.state + " → " + screen.to + " · " + screen.choice.label)
                    .desktopUIFont(.body, weight: .medium)
            } else {
                Text(verbatim: screen.choice.label)
                if review == nil {
                    TextField(label("Summary (required)", "摘要（必填）"), text: $title)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("jira-summary")
                } else { Text(verbatim: title) }
            }
            if let review {
                preview(review)
            } else {
                fields
            }
            Button(label("Discard form", "放弃表单"), role: .cancel, action: cancel)
        }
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
                if input == nil {
                    Text(label("Complete required fields and check lengths. Use one line per field, up to 255 characters for the summary and 4,096 for the combined field entries.",
                               "请填写必填项并检查长度。各项仅限单行，摘要最多 255 个字符，其余字段连同字段名合计最多 4096 个字符。"))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                }
                Button(label("Review changes", "预览变更")) { review = input }
                    .disabled(input == nil).accessibilityIdentifier("jira-preview")
            }
        }
    }

    private func preview(_ row: ComponentJSON) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(screen.fields) { field in
                if let value = values[field.id] {
                    Text(verbatim: field.title + " · " + field.id).desktopUIFont(.callout, weight: .medium)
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
            }.disabled(input != row).accessibilityIdentifier("jira-submit")
            Button(label("Continue editing", "继续编辑")) { review = nil }
        }
    }
}

private struct JiraFieldInput: View {
    let field: JiraFields.Field
    let chinese: Bool
    @Binding var value: String

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var title: String {
        field.title + " · " + field.id + (field.required ? label(" (required)", "（必填）") : label(" (optional)", "（可选）"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).desktopUIFont(.callout, weight: .medium)
            switch field.kind {
            case .text:
                TextField(title, text: $value).textFieldStyle(.roundedBorder).accessibilityLabel(title)
            case .day:
                dayPicker
            case .option:
                Picker(title, selection: $value) {
                    Text(label("Choose…", "请选择…")).tag("")
                    ForEach(field.choices) { choice in Text(verbatim: choice.label).tag(choice.id) }
                }.labelsHidden().accessibilityLabel(title)
            case .options:
                ForEach(field.choices) { choice in
                    Toggle(choice.label, isOn: selection(choice.id)).toggleStyle(.checkbox)
                }
            case .unsupported:
                Text(label("Only available in Jira", "仅可在 Jira 中填写")).foregroundStyle(.secondary)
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
                Text(verbatim: value).desktopUIFont(.caption).foregroundStyle(.secondary)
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
