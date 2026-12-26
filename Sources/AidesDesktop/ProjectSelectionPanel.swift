import AidesCore
import SwiftUI

extension ProjectRowSelection {
    /// Project views have no automatic data sources. A page reload after each
    /// action would consume the only explicit result, including board previews.
    @MainActor
    static func preservesResult(_ form: ComponentActionForm, binding: ComponentJSON,
                                client: ComponentClient, page: ComponentPage?) -> Bool {
        guard let page, page.editor == nil, page.sources.isEmpty,
              lists[binding.text("entry")] != nil,
              let id = form.actionID, let action = page.action(id),
              let result = form.result, result["resource"] == form.fields["resource"],
              result["resource"] == form.submittedFields?["resource"],
              page.resultNode(for:id)?.text("itemsKey") == "items" else { return false }
        return client.projectGrant(action,binding:binding,resource:result.text("resource"))
    }

    static func validAccount(_ account: ComponentJSON, profile: String, action: String) -> Bool {
        guard account.text("declaration") == profile, UUID(uuidString: account.fieldID) != nil else { return false }
        let scopes = Set(account.strings("scopes"))
        switch profile {
        case "asana":
            return account.text("method") == "oauth" && account.text("origin") == "https://app.asana.com" &&
                scopes.isSuperset(of:["users.read","workspaces.read","projects.read","tasks.read"])
        case "trello":
            return account.text("method") == "token" && account.text("origin") == "https://api.trello.com" &&
                scopes.contains("read")
        case "jira":
            return account.text("method") == "oauth" && account.text("origin") == "https://api.atlassian.com" &&
                scopes.contains("read") && (action != "members" || scopes.contains("users"))
        default: return false
        }
    }

    /// A page name alone never selects a profile. Require the reviewed source,
    /// operation, host capability and every resource in the submitted request.
    @MainActor
    static func grants(_ action: ComponentJSON, binding: ComponentJSON, page: ComponentPage,
                       client: ComponentClient, lease: ComponentServiceDraft) -> Set<String> {
        let profile = binding.text("entry")
        guard lease.current(client,binding:binding,page:page,online:true), client.areaEnabled,
              client.area?.uuidString == binding.text("area"), page.sources.isEmpty, page.editor == nil,
              page.content["presentationVersion"]?.intValue == 4,
              page.action(action.fieldID) == action, matches(action,profile:profile),
              let node = page.resultNode(for:action.fieldID), node.text("itemsKey") == "items",
              ["id","title"].allSatisfy(node.strings("fields").contains),
              ["members","sections"].contains(action.fieldID) || node.strings("fields").contains("version"),
              action.fieldID != "tasks" || node.strings("fields").contains("projectResource"),
              let op = client.nativeHostOperation(action,page:binding),
              op.strings("resources") == [profile == "trello" ? "board" : "project"],
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              validAccount(account,profile:profile,action:action.fieldID),
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              client.isMember(package),
              let view = package["manifest"]?.items("views").first(where: { $0.fieldID == profile }),
              view.strings("requires") == ["connector:" + profile] else { return [] }
        return Set(connector.strings("resources").filter {
            client.projectGrant(action,binding:binding,resource:$0)
        })
    }
}

/// Replacing a response dismisses its picker, including a keyboard
/// highlight that might otherwise apply to a different row or version.
struct ProjectPickerResponse: Hashable {
    let action: String
    let result: ComponentJSON

    func hash(into hasher: inout Hasher) {
        hasher.combine(action)
        hasher.combine(result.text("resource"))
        hasher.combine(result.text("asOf"))
        // ComponentJSON is Equatable, so equality also checks every other
        // field, including assignees and sections without a version.
        for row in result.items("items") {
            hasher.combine(row.fieldID)
            hasher.combine(row.text("version"))
        }
    }
}

/// No perform closure. Picking an option only updates the active local form.
/// All reads, proposals and approvals still require their own explicit actions.
struct ProjectSelectionPanel: View {
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    @Binding var form: ComponentActionForm
    let lease: ComponentServiceDraft

    private var profile: String { binding.text("entry") }
    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    private func grants(_ action: ComponentJSON) -> Set<String> {
        return ProjectRowSelection.grants(action,binding:binding,page:page,client:client,lease:lease)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if let id = ProjectRowSelection.lists[profile], let action = page.action(id) {
                let resources = grants(action)
                if !resources.isEmpty {
                    controls(action,resources:resources.sorted())
                    if form.fields.flag("selected"), resources.contains(form.fields.text("resource")) {
                        selected
                    }
                }
            }
            if let id = form.actionID, let action = page.action(id), let result = form.result,
               ProjectRowSelection.preservesResult(form,binding:binding,client:client,page:page) {
                status(result)
                if form.submittedFields == form.fields, form.submittedRow == .null,
                   ["ok","partial"].contains(result.text("status")),
                   let requested = ProjectRowSelection.resources(profile:profile,fields:form.fields),
                   requested.isSubset(of:grants(action)), !result.items("items").isEmpty {
                    choices(action,result:result)
                }
            }
        }
        .desktopUIFont(.body)
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .privacySensitive()
        .accessibilityElement(children:.contain)
    }

    private func change(_ key: String, to value: String) {
        let fields = form.fields
        guard fields[key] != .string(value) else { return }
        form.fields = ProjectRowSelection.edit(fields.updating(key,.string(value)),previous:fields,binding:binding)
        form.clearSubmission()
    }

    @ViewBuilder private func controls(_ action: ComponentJSON, resources: [String]) -> some View {
        let title = profile == "trello" ? label("Choose board","选择看板") : label("Choose project","选择项目")
        DesktopPicker(title, selection: Binding(
            get: { form.fields.text("resource") },
            set: { resource in
                if grants(action).contains(resource) { change("resource", to: resource) }
            }
        ), options: resources.map { DesktopOption($0, $0) }, showsLabel: false)
        .accessibilityIdentifier("project-select-resource")
        let zone = TimeZone.current.identifier
        if zone != form.fields.text("zone") {
            Button(label("Use my time zone","使用本机时区") + " · " + zone) {
                if !grants(action).isEmpty { change("zone",to:zone) }
            }.desktopLink()
        }
        if profile == "asana", !form.fields.text("also").isEmpty {
            Text(label("Select a task to work in its project. Clear additional projects before listing sections or creating tasks.",
                       "选择任务后会进入它所属的项目。查看分区或新建任务前，请清空附加项目。"))
                .foregroundStyle(DesktopSecondary())
        }
        if profile == "trello", form.fields.flag("composing"), !form.fields.text("targetSection").isEmpty {
            Text(label("After editing the title or list, load lists again before creating the card.",
                       "修改标题或目标列表后，请重新读取列表，再创建卡片。")).foregroundStyle(DesktopSecondary())
        }
    }

    private var selected: some View {
        VStack(alignment:.leading,spacing:4) {
            Text(verbatim:label("Selected for editing","已选择编辑对象") + " · " + form.fields.text("previous"))
                .desktopUIFont(.headline)
            Text(verbatim:form.fields.text("resource") + " · " + form.fields.fieldID)
                .foregroundStyle(DesktopSecondary())
            if profile == "jira" {
                Text(label("Read issue details to load workflow transitions.","请先查看问题详情，再读取工作流转换。"))
                    .foregroundStyle(DesktopSecondary())
            }
            Button(label("Clear selection and edits","清除选择与编辑内容")) {
                ProjectRowSelection.reset(&form,binding:binding)
            }.accessibilityIdentifier("project-clear-selection")
        }
    }

    @ViewBuilder private func status(_ result: ComponentJSON) -> some View {
        let message = switch result.text("status") {
        case "ok": label("Loaded","已读取")
        case "empty": label("No results","没有结果")
        case "partial": label("Partial results","部分结果")
        case "rateLimited": label("Rate limited","请求受限")
        case "offline": label("Offline","离线")
        default: label("Unavailable","暂不可用")
        }
        let verified = result.flag("verified")
        Text(verbatim:verified ? label("Verified by the service","服务已回读核实") : message)
            .desktopUIFont(.headline)
        let visibility = switch result.text("visibility") {
        case "public": label("Public","公开")
        case "private": label("Private","私密")
        case "org": label("Visible to workspace","工作区可见")
        case "enterprise": label("Visible to enterprise","企业可见")
        default: ""
        }
        let values = [result.text("site"),result.text("project"),result.text("resource"),visibility,result.text("asOf")]
        let info = values.filter { !$0.isEmpty }
        Text(verbatim:info.joined(separator:" · ")).foregroundStyle(DesktopSecondary())
        if profile == "asana", let completed = result["completed"]?.intValue, let total = result["total"]?.intValue {
            let partial = result.flag("progressPartial") ? label(" (partial count)","（部分统计）") : ""
            Text(verbatim:label("Completed","已完成") + " \(completed) / \(total)" + partial)
        }
        if let seconds = result["retryAfter"]?.intValue {
            Text(verbatim:label("Retry after \(seconds) seconds","请在 \(seconds) 秒后重试"))
        }
        if !result.text("next").isEmpty {
            Text(verbatim:label("Next page","下一页") + " · " + result.text("next"))
        }
    }

    @ViewBuilder private func choices(_ action: ComponentJSON, result: ComponentJSON) -> some View {
        let members = action.fieldID == "members", sections = action.fieldID == "sections"
        let title = members ? label("Choose assignee","选择负责人") :
            sections ? label("Choose destination","选择目标分区或列表") :
            label("Select for editing","选择用于编辑")
        if members && !form.fields.flag("selected") {
            Text(label("Select a work item before choosing an assignee.","请选择工作项后再选择负责人。"))
        } else if sections && !(profile == "asana" ? form.fields.flag("selected") : form.fields.flag("composing")) {
            Text(profile == "asana" ? label("Select a task before choosing a section.","请选择任务后再选择分区。") :
                    label("Start a new card before choosing its list.","请先展开新建卡片，再选择目标列表。"))
        } else {
            let rows = result.items("items")
            let response = ProjectPickerResponse(action: action.fieldID, result: result)
            let options = rows.map { row in
                let caption = ["key", "id", "projectResource", "title"].map { row.text($0) }.filter { !$0.isEmpty }
                return DesktopOption<String?>(row.fieldID, caption.joined(separator: " · "))
            }
            DesktopPicker(title, selection: Binding<String?>(
                get: { nil },
                set: { id in
                    guard let id, form.actionID == response.action, form.result == response.result,
                          let index = rows.firstIndex(where: { $0.fieldID == id }) else { return }
                    _ = ProjectRowSelection.fill(&form, binding: binding, action: action, granted: grants(action),
                                                 index: index, row: rows[index])
                }
            ), options: options, showsLabel: false)
            .accessibilityIdentifier("project-select-" + action.fieldID)
            .id(response)
            if !members && !sections {
                Text(label("Selecting a row replaces current edits. Use the form below to review changes.",
                           "选择一行会清除原有编辑内容。请在下方表单中核对更改。")).foregroundStyle(DesktopSecondary())
            }
        }
    }
}
