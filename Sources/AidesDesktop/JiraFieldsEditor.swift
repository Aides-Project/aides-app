import AidesCore
import SwiftUI

struct JiraScreenEditor: View {
    let screen: JiraFields
    let language: AppLanguage
    let account: String
    let submit: (ComponentJSON) -> Void
    let cancel: () -> Void

    @ViewState private var title = ""
    @ViewState private var values = [String:String]()
    @ViewState private var review: ComponentJSON?

    private var input: ComponentJSON? { screen.submission(title: title, values: values) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(screen.issue == nil ? L10n.text("Create Jira issue", language: language) :
                    L10n.text("Change Jira status", language: language)).desktopUIFont(.headline)
            NativePanelFact(L10n.text("Account", id: "component.forms.account", language: language), account)
            NativePanelFact(L10n.text("Site", id: "component.forms.site", language: language), screen.target.site)
            NativePanelFact(L10n.text("Project", id: "component.projects.project", language: language), screen.target.project)
            DisclosureGroup(L10n.text("Resource details", language: language)) {
                NativePanelFact(L10n.text("Resource", language: language), screen.target.resource)
                if let issue = screen.issue { NativePanelFact(L10n.text("Issue ID",
                    id: "component.jira.issueID", language: language), issue.id) }
            }.textSelection(.enabled)
            if let issue = screen.issue {
                Text(verbatim: issue.label)
                NativePanelFact(L10n.text("Transition", id: "component.jira.transition", language: language), screen.choice.label)
                Text(verbatim: issue.state + " → " + screen.to)
                    .desktopUIFont(.body, weight: .medium)
            } else {
                Text(verbatim: screen.choice.label)
                let summary = L10n.text("Summary (required)", id: "component.jira.summaryRequired", language: language)
                Text(summary).desktopUIFont(.callout)
                if review == nil {
                    TextField(summary, text: $title, prompt: Text(L10n.text("Up to 255 characters", language: language)))
                        .desktopInput()
                        .accessibilityIdentifier("jira-summary")
                    if !title.isEmpty && !JiraFields.validSummary(title) {
                        Text(L10n.text("Enter one nonblank line of up to 255 characters (1,024 bytes).", language: language))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                } else { Text(verbatim: title) }
            }
            if let review {
                preview(review)
            } else {
                fields
            }
            Button(L10n.text("Discard form", language: language), role: .cancel, action: cancel)
        }
        .buttonStyle(.desktopFlat)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(screen.fields) { field in
                JiraFieldInput(field: field, language: language, value: Binding(
                    get: { values[field.id] ?? "" },
                    set: { values[field.id] = $0.isEmpty ? nil : $0 }
                ))
            }
            if screen.fields.contains(where: { $0.kind == .unsupported && $0.required }) {
                Text(L10n.text("Complete this form in Jira. A required field needs the original screen.", language: language))
                    .foregroundStyle(DesktopWarning())
            } else {
                if input == nil, screen.issue != nil || JiraFields.validSummary(title),
                   screen.fields.allSatisfy({ $0.accepts(values[$0.id] ?? "") }) {
                    Text(L10n.text("Shorten the entries. All fields including IDs must fit in 4,096 characters.", language: language))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                Button(L10n.text("Review changes", id: "component.jira.reviewChanges", language: language)) { review = input }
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
            Text(L10n.text("Issue readers may see changes and unrestricted comments. Jira may notify collaborators. Someone else can edit the issue during approval. If the result is unclear, check Jira before retrying.", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            Button(screen.issue == nil ? L10n.text("Request issue creation", language: language) :
                    L10n.text("Request transition", language: language)) {
                guard review == row, input == row else { return }
                review = nil
                submit(row)
            }.buttonStyle(.desktopFlatProminent).disabled(input != row).accessibilityIdentifier("jira-submit")
            Button(L10n.text("Continue editing", language: language)) { review = nil }
        }
    }
}

private extension JiraFields.Field {
    var caption: String { title == id ? title : title + " (" + id + ")" }
}

private struct JiraFieldInput: View {
    let field: JiraFields.Field
    let language: AppLanguage
    @Binding var value: String

    private var title: String {
        field.required
            ? L10n.text("\(field.caption) (required)", id: "component.jira.requiredField", language: language)
            : L10n.text("\(field.caption) (optional)", id: "component.jira.optionalField", language: language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).desktopUIFont(.callout)
            switch field.kind {
            case .text:
                TextField(title, text: $value, prompt: Text(L10n.text("One line", language: language)))
                    .desktopInput().accessibilityLabel(title)
                if !value.isEmpty && !field.accepts(value) {
                    Text(L10n.text("Use one nonblank line of up to 4,096 bytes.", language: language))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            case .day:
                dayPicker
            case .option:
                DesktopPicker(title, selection: $value, options: [
                    DesktopOption("", L10n.text("Choose…", id: "component.forms.chooseOption", language: language))
                ] + field.choices.map { DesktopOption($0.id, $0.title, detail: "#" + $0.id) }, showsLabel: false)
            case .options:
                ForEach(field.choices) { choice in
                    Toggle(choice.label, isOn: selection(choice.id)).toggleStyle(.checkbox)
                }
            case .unsupported:
                Text(L10n.text("Only available in Jira", language: language)).foregroundStyle(DesktopSecondary())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jira-field-" + field.id)
    }

    private var dayPicker: some View {
        VStack(alignment: .leading) {
            Toggle(L10n.text("Include date",
                id: "component.jira.includeDate", language: language), isOn: Binding(get: { !value.isEmpty }, set: { include in
                let local = TimeZone.current.secondsFromGMT()
                value = include ? JiraFields.Field.day(Date.now.addingTimeInterval(Double(local))) : ""
            })).toggleStyle(.checkbox).accessibilityLabel(title)
            if let date = JiraFields.Field.date(value) {
                DatePicker(title, selection: Binding(get: { date }, set: { value = JiraFields.Field.day($0) }),
                           displayedComponents: .date)
                    .labelsHidden().accessibilityLabel(title)
                    .environment(\.timeZone, .gmt)
                    .environment(\.locale, language.resolved.locale)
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
