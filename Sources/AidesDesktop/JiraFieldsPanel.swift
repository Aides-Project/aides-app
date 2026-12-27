import AidesCore
import SwiftUI

struct JiraFieldsPanel: View {
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let form: ComponentActionForm
    let perform: (String, ComponentJSON) -> Void

    private struct Pending {
        let id = UUID()
        let grant: JiraFieldsAccess
        let request: JiraFields.Read
    }

    @ViewState private var pending: Pending?

    private var access: JiraFieldsAccess? {
        guard page.content["presentationVersion"]?.intValue == 4 else { return nil }
        return JiraFieldsAccess(client, binding: binding, page: page, fields: form.fields)
    }

    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    var body: some View {
        let grant = access
        VStack(alignment: .leading, spacing: 10) {
            if let grant {
                if grant.operations.isSuperset(of: JiraFieldsAccess.create) {
                    Button(label("New Jira issue…", "新建 Jira 问题…")) { read(.types(grant.resource), grant) }
                        .accessibilityIdentifier("jira-new-issue")
                } else {
                    Text(label("Creating issues requires issue types, fields and create access.",
                               "新建问题需要读取问题类型、字段及创建问题的权限。")).foregroundStyle(DesktopSecondary())
                }
                if let result = form.result, let action = form.actionID, grant.operations.contains(action) {
                    content(result, action: action, grant: grant)
                }
            } else {
                Text(label("Choose an authorized Jira project to use issue forms.",
                           "请选择已授权的 Jira 项目以使用问题表单。")).foregroundStyle(DesktopSecondary())
            }
        }
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: grant) { pending = nil }
        .onChange(of: form.fields) { pending = nil }
        .onChange(of: form.actionID) {
            if form.actionID != pending?.request.action { pending = nil }
        }
        .onDisappear { pending = nil }
    }

    private func read(_ request: JiraFields.Read, _ grant: JiraFieldsAccess) {
        guard grant == access, grant.operations.contains(request.action),
              request.input.text("resource") == grant.resource else { return }
        pending = Pending(grant: grant, request: request)
        perform(request.action, request.input)
    }

    @ViewBuilder private func content(_ result: ComponentJSON, action: String, grant: JiraFieldsAccess) -> some View {
        if ["issues","detail"].contains(action), form.submittedFields == form.fields,
           let target = JiraFields.Target(result, resource: grant.resource) {
            let issues = JiraFields.issues(result, resource: grant.resource, detail: action == "detail")
            if !issues.isEmpty {
                if grant.operations.isSuperset(of: JiraFieldsAccess.transition) {
                    JiraReadPicker(chinese: chinese, requests: issues.map { .transitions(target, $0) }) {
                        read($0, grant)
                    }.id(target.resource + result.text("asOf") + action)
                } else {
                    Text(label("Workflow changes require access to transitions, their forms and updates.",
                               "变更工作流需要读取可用转换、表单及更新问题的权限。")).foregroundStyle(DesktopSecondary())
                }
            }
        } else if ["create","transition"].contains(action), let submitted = form.submittedRow {
            if let issue = JiraFields.verified(result, action: action, submitted: submitted) {
                Label(label("Verified in Jira", "已在 Jira 回读核实"), systemImage: "checkmark.circle")
                Text(verbatim: issue.label)
                NativePanelFact(label("Status","状态"), issue.state)
            } else {
                Text(label("Check Jira before retrying. The result could not be verified.",
                           "无法核实结果。重试前请先在 Jira 核对。")).foregroundStyle(DesktopWarning())
            }
        } else if let pending, pending.grant == grant, pending.request.matches(form) {
            if let screen = JiraFields(result, for: pending.request), grant.operations.contains(screen.action) {
                JiraScreenEditor(screen: screen, chinese: chinese, account: client.accountLabel(grant.account)) { input in
                    guard self.pending?.id == pending.id, grant == access,
                          pending.request.matches(form), form.result == result else { return }
                    self.pending = nil
                    perform(screen.action, input)
                } cancel: {
                    self.pending = nil
                }
                .id(screen.version + pending.id.uuidString)
            } else if result.text("status") == "empty" {
                Text(label("Jira returned no available choices.", "Jira 未返回可用选项。")).foregroundStyle(DesktopSecondary())
            } else {
                let choices = pending.request.choices(result)
                if !choices.isEmpty {
                    JiraReadPicker(chinese: chinese, requests: choices) { read($0, grant) }.id(pending.id)
                } else {
                    Text(label("The Jira form is unavailable. Reload the issue or project before continuing.",
                               "Jira 表单不可用。请重新读取问题或项目后继续。")).foregroundStyle(DesktopWarning())
                }
            }
        }
    }
}

private struct JiraReadPicker: View {
    let chinese: Bool
    let requests: [JiraFields.Read]
    let read: (JiraFields.Read) -> Void
    @ViewState private var selection = ""

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    private func id(_ request: JiraFields.Read) -> String {
        switch request {
        case .types: ""
        case .transitions(_, let issue): issue.id
        case .fields(_, let type): type.id
        case .form(_, _, let transition, _): transition.id
        }
    }

    private func name(_ request: JiraFields.Read) -> String {
        switch request {
        case .types: ""
        case .transitions(_, let issue): issue.label
        case .fields(_, let type): type.title
        case .form(_, _, let transition, _): transition.title
        }
    }

    private func detail(_ request: JiraFields.Read) -> String? {
        switch request {
        case .types: nil
        case .transitions(_, let issue): issue.state
        case .fields(_, let type): "#" + type.id
        case .form(_, let issue, let transition, let to): issue.state + " → " + to + " (#" + transition.id + ")"
        }
    }

    var body: some View {
        let first = requests.first
        let title = switch first {
        case .transitions: label("Issue to transition", "待转换的问题")
        case .fields: label("Issue type", "问题类型")
        default: label("Available transitions", "可用转换")
        }
        let selected = requests.first(where: { id($0) == selection })
        VStack(alignment: .leading, spacing: 8) {
            if case .form(_, let issue, _, _) = first { Text(verbatim: issue.label) }
            Text(title).desktopUIFont(.callout)
            DesktopPicker(title, selection: $selection, options: [
                DesktopOption("", label("Choose…", "请选择…"))
            ] + requests.map { DesktopOption(id($0), name($0), detail: detail($0)) }, showsLabel: false)
            if let selected, let note = detail(selected) {
                Text(verbatim: note).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            let workflow = first?.action == "transitions"
            Button(workflow ? label("Load transitions", "读取可用转换") : label("Load form", "读取表单")) {
                if let selected { read(selected) }
            }.disabled(selected == nil)
        }
    }
}
