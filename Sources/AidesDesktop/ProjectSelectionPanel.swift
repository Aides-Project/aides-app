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

/// The services return a one-based *page number*, never a token to submit.
/// Only offer adjacent numbers within the bounds enforced by each route.
struct ProjectPanelPages: Equatable {
    let current: Int
    let previous, next: Int?

    init?(profile: String, action: String, fields: ComponentJSON, result: ComponentJSON) {
        let limit = profile == "trello" ? 40 : 10
        let value = fields.text("page")
        guard ProjectRowSelection.lists[profile] == action,
              ["ok", "partial", "empty"].contains(result.text("status")),
              fields["resource"] == result["resource"], !fields.text("resource").isEmpty,
              let page = Int(value.isEmpty ? "1" : value), (1...limit).contains(page) else { return nil }
        current = page
        previous = page > 1 ? page - 1 : nil
        next = page < limit && result.text("next") == String(page + 1) ? page + 1 : nil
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
    private var language: AppLanguage { page.copy.controlLanguage }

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
                status(result, action: id)
                if form.submittedFields == form.fields, form.submittedRow == .null,
                   ["ok","partial"].contains(result.text("status")),
                   let requested = ProjectRowSelection.resources(profile:profile,fields:form.fields),
                   requested.isSubset(of:grants(action)), !result.items("items").isEmpty {
                    choices(action,result:result)
                }
                if form.submittedFields == form.fields, form.submittedRow == .null,
                   let pages = ProjectPanelPages(profile: profile, action: id, fields: form.fields, result: result),
                   pages.previous != nil || pages.next != nil {
                    pagination(pages, action: action, result: result)
                }
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .privacySensitive()
        .accessibilityElement(children:.contain)
    }

    private func pagination(_ pages: ProjectPanelPages, action: ComponentJSON, result: ComponentJSON) -> some View {
        func setPage(_ number: Int) {
            guard form.actionID == action.fieldID, form.result == result, form.fields == form.submittedFields,
                  let requested = ProjectRowSelection.resources(profile: profile, fields: form.fields),
                  requested.isSubset(of: grants(action)) else { return }
            change("page", to: String(number))
        }
        return VStack(alignment: .leading, spacing: 4) {
            NativePanelActions {
                if let previous = pages.previous {
                    Button(L10n.text("Set previous page", language: language)) { setPage(previous) }
                }
                Text(L10n.text("Page \(pages.current.formatted(.number.locale(language.resolved.locale)))",
                    id: "component.forms.page", language: language)).monospacedDigit()
                if let next = pages.next {
                    Button(L10n.text("Set next page", language: language)) { setPage(next) }
                }
            }
            Text(L10n.text("Changing the page clears edits. Run the search again to load it.", language: language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }

    private func change(_ key: String, to value: String) {
        let fields = form.fields
        guard fields[key] != .string(value) else { return }
        form.fields = ProjectRowSelection.edit(fields.updating(key,.string(value)),previous:fields,binding:binding)
        form.clearSubmission()
    }

    @ViewBuilder private func controls(_ action: ComponentJSON, resources: [String]) -> some View {
        let title = profile == "trello" ? L10n.text("Choose board", id: "component.trello.chooseBoard", language: language)
            : L10n.text("Choose project", id: "component.projects.chooseProject", language: language)
        DesktopPicker(title, selection: Binding(
            get: { form.fields.text("resource") },
            set: { resource in
                if grants(action).contains(resource) { change("resource", to: resource) }
            }
        ), options: resources.map { DesktopOption($0, $0) }, placeholder: title)
        .accessibilityIdentifier("project-select-resource")
        let zone = TimeZone.current.identifier
        if zone != form.fields.text("zone") {
            NativePanelFact(L10n.text("Local time zone", language: language), zone)
            Button(L10n.text("Use my time zone", language: language)) {
                if !grants(action).isEmpty { change("zone",to:zone) }
            }.desktopLink()
        }
        if profile == "asana", !form.fields.text("also").isEmpty {
            Text(L10n.text("Select a task to work in its project. Clear additional projects before listing sections or creating tasks.", language: language))
                .foregroundStyle(DesktopSecondary())
        }
        if profile == "trello", form.fields.flag("composing"), !form.fields.text("targetSection").isEmpty {
            Text(L10n.text("After editing the title or list, load lists again before creating the card.", language: language))
                .foregroundStyle(DesktopSecondary())
        }
    }

    private var selected: some View {
        VStack(alignment:.leading,spacing:4) {
            NativePanelFact(L10n.text("Selected for editing", language: language), form.fields.text("previous"))
            NativePanelFact("ID", form.fields.fieldID)
            if profile == "jira" {
                Text(L10n.text("Read issue details to load workflow transitions.", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
            Button(L10n.text("Clear selection and edits", language: language)) {
                ProjectRowSelection.reset(&form,binding:binding)
            }.accessibilityIdentifier("project-clear-selection")
        }
    }

    @ViewBuilder private func status(_ result: ComponentJSON, action: String) -> some View {
        let message = switch result.text("status") {
        case "ok": L10n.text("Loaded", id: "component.projects.loaded", language: language)
        case "empty": L10n.text("No results", id: "component.projects.noResults", language: language)
        case "partial": L10n.text("Partial results", language: language)
        case "rateLimited": L10n.text("Rate limited", id: "component.projects.rateLimited", language: language)
        case "offline": L10n.text("Offline", language: language)
        default: L10n.text("Unavailable", id: "component.projects.unavailable", language: language)
        }
        // Jira and Trello own these receipts. A generic flag must not
        // contradict their stricter per-item readback checks.
        let specific = (profile == "jira" && ["create", "transition"].contains(action)) ||
            (profile == "trello" && action == "move")
        if !specific {
            if result.flag("verified") && result.text("status") == "ok" {
                Label(L10n.text("Verified by the service", language: language), systemImage: "checkmark.circle")
            } else if ["create", "move", "assign", "due", "comment", "complete", "reopen", "archive"].contains(action) {
                Text(L10n.text("Change unconfirmed. Check the original before retrying.", language: language))
                    .foregroundStyle(DesktopWarning())
            } else {
                Text(verbatim: message).desktopUIFont(.headline)
            }
        }
        let visibility = switch result.text("visibility") {
        case "public": L10n.text("Public", id: "component.forms.publicVisibility", language: language)
        case "private": L10n.text("Private", id: "component.forms.privateVisibility", language: language)
        case "org": L10n.text("Visible to workspace", language: language)
        case "enterprise": L10n.text("Visible to enterprise", language: language)
        default: ""
        }
        NativePanelFact(L10n.text("Site", id: "component.forms.site", language: language), result.text("site"))
        NativePanelFact(profile == "trello" ? L10n.text("Board", id: "component.trello.board", language: language)
            : L10n.text("Project", id: "component.projects.project", language: language), result.text("project"))
        NativePanelFact(L10n.text("Visibility", id: "component.forms.visibility", language: language), visibility)
        NativePanelFact(L10n.text("As of", id: "component.forms.asOf", language: language), result.text("asOf"))
        if profile == "asana", let completed = result["completed"]?.intValue, let total = result["total"]?.intValue {
            let done = completed.formatted(.number.locale(language.resolved.locale))
            let count = total.formatted(.number.locale(language.resolved.locale))
            Text(verbatim: result.flag("progressPartial")
                ? L10n.text("Completed \(done) / \(count) (partial count)", id: "component.projects.partialProgress", language: language)
                : L10n.text("Completed \(done) / \(count)", id: "component.projects.progress", language: language))
        }
        if let seconds = result["retryAfter"]?.intValue {
            Text(verbatim:L10n.plural("component.projects.retryAfter", count: seconds, language: language))
        }
    }

    @ViewBuilder private func choices(_ action: ComponentJSON, result: ComponentJSON) -> some View {
        let members = action.fieldID == "members", sections = action.fieldID == "sections"
        let title = members ? L10n.text("Choose assignee", id: "component.projects.chooseAssignee", language: language) :
            sections ? L10n.text("Choose destination", id: "component.projects.chooseDestination", language: language) :
            L10n.text("Select for editing", language: language)
        if members && !form.fields.flag("selected") {
            Text(L10n.text("Select a work item before choosing an assignee.", language: language))
        } else if sections && !(profile == "asana" ? form.fields.flag("selected") : form.fields.flag("composing")) {
            Text(profile == "asana" ? L10n.text("Select a task before choosing a section.", language: language) :
                    L10n.text("Start a new card before choosing its list.", language: language))
        } else {
            let rows = result.items("items")
            let response = ProjectPickerResponse(action: action.fieldID, result: result)
            let options = rows.map { row in
                let key = row.text("key")
                let name = key.isEmpty ? row.text("title") : key + "  " + row.text("title")
                let project = row.text("projectResource")
                let detail = project.isEmpty || form.fields.text("also").isEmpty ? row.fieldID : project + " (#" + row.fieldID + ")"
                return DesktopOption<String?>(row.fieldID, name, detail: detail)
            }
            DesktopPicker(title, selection: Binding<String?>(
                get: { nil },
                set: { id in
                    guard let id, form.actionID == response.action, form.result == response.result,
                          let index = rows.firstIndex(where: { $0.fieldID == id }) else { return }
                    _ = ProjectRowSelection.fill(&form, binding: binding, action: action, granted: grants(action),
                                                 index: index, row: rows[index])
                }
            ), options: options, placeholder: title, showsLabel: false)
            .accessibilityIdentifier("project-select-" + action.fieldID)
            .id(response)
            if !members && !sections {
                Text(L10n.text("Selecting a row replaces current edits. Use the form below to review changes.", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
        }
    }
}
