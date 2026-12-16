import AidesCore
import SwiftUI

struct ComponentRules: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @ViewState private var adding = false

    var body: some View {
        Section(L10n.text("Automations")) {
            ForEach(client.rules, id: \.fieldID) { rule in
                VStack(alignment: .leading, spacing: 8) {
                    Text(rule.fieldName).font(.headline)
                    Text([rule.text("trigger"), rule.text("schedule"), rule.text("timeZone"),
                          rule.text("status")].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                    if let result = rule["result"] {
                        DisclosureGroup(L10n.text("Result")) { Text(result.printable).textSelection(.enabled) }
                    }
                    HStack {
                        Button(L10n.text("Run now")) { manage(rule, "runRule", L10n.text("Run now")) }
                            .disabled(!rule.flag("enabled"))
                        Button(rule.flag("enabled") ? L10n.text("Pause") : L10n.text("Resume")) {
                            manage(rule, "pauseRule", rule.flag("enabled") ? L10n.text("Pause") : L10n.text("Resume"))
                        }
                        Spacer()
                        Button(L10n.text("Remove"), role: .destructive) { manage(rule, "removeRule", L10n.text("Remove")) }
                    }
                }
            }
            Button(L10n.text("New automation…")) { adding = true }
        }
        .sheet(isPresented: $adding) {
            ComponentRuleEditor(workspace: workspace, client: client, revision: revision)
        }
    }

    private func manage(_ rule: ComponentJSON, _ action: String, _ label: String) {
        confirmation = ComponentConfirmation(title: L10n.text("Automations"), summary: rule.fieldName + " · " + rule.text("operation"),
            button: label, destructive: action == "removeRule") {
            try await client.change(action, ["rule": .string(rule.fieldID), "enabled": .bool(!rule.flag("enabled"))], at: revision)
        }
    }
}

private struct ComponentRuleEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var bindingID = ""
    @ViewState private var operation = ""
    @ViewState private var trigger = "manual"
    @ViewState private var time = Date()
    @ViewState private var model = ""
    @ViewState private var input = ComponentJSON.object([:])
    @ViewState private var budget = 1
    @ViewState private var error: String?

    private var choices: [ComponentJSON] {
        client.bindings.filter { $0.text("kind") == "connector" && $0.flag("enabled") && $0.items("projects").isEmpty }
    }
    private var binding: ComponentJSON? { choices.first { $0.fieldID == bindingID } }
    private var connector: ComponentJSON? {
        guard let binding else { return nil }
        return client.installations.first { $0.fieldID == binding.text("installation") }?["connectors"]?[binding.text("entry")]
    }
    private var operations: [ComponentJSON] {
        (connector?.items("operations") ?? []).filter {
            $0.strings("availability").contains("automation") && binding?.strings("operations").contains($0.fieldID) == true
        }
    }
    private var selected: ComponentJSON? { operations.first { $0.fieldID == operation } }

    var body: some View {
        VStack(alignment: .leading) {
            Text(L10n.text("Automations")).font(.title2)
            if let error { Text(error).foregroundStyle(.orange) }
            Form {
                Section {
                    TextField(L10n.text("Name"), text: $name)
                    Picker(L10n.text("Connector"), selection: $bindingID) {
                        Text(L10n.text("None")).tag("")
                        ForEach(choices, id: \.fieldID) { Text($0.fieldName + " · " + String($0.fieldID.prefix(8))).tag($0.fieldID) }
                    }.onChange(of: bindingID) { operation = ""; input = .object([:]) }
                    Picker(L10n.text("Operation"), selection: $operation) {
                        Text(L10n.text("None")).tag("")
                        ForEach(operations, id: \.fieldID) { Text($0.permissionLabel).tag($0.fieldID) }
                    }.onChange(of: operation) { input = .object([:]) }
                    Picker(L10n.text("Trigger"), selection: $trigger) {
                        ForEach(["manual","schedule","data","external"], id: \.self) { Text(L10n.lookup($0.capitalized)).tag($0) }
                    }
                    if trigger == "schedule" {
                        DatePicker(TimeZone.current.identifier, selection: $time, displayedComponents: .hourAndMinute)
                    }
                    Stepper(L10n.text("Run limit \(budget)"), value: $budget, in: 1...100)
                    Picker(L10n.text("Model"), selection: $model) {
                        Text(L10n.text("None")).tag("")
                        ForEach(workspace.state.models) { Text($0.name).tag($0.id.uuidString) }
                    }
                }
                if let schema = selected?["input"] { ComponentConfiguration(schema: schema, value: $input).id(operation) }
                Text(L10n.text("This permission applies to background runs, independently of your chats."))
                    .font(.caption).foregroundStyle(.secondary)
            }.formStyle(.grouped)
            HStack {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.text("Authorize and enable")) { save() }
                    .disabled(name.trimmed.isEmpty || selected == nil || client.busy)
            }
        }.padding().frame(width: 480, height: 500)
    }

    private func save() {
        var body: ComponentClient.Payload = ["binding": .string(bindingID), "name": .string(name.trimmed),
            "trigger": .string(trigger), "operation": .string(operation), "input": input, "budget": .number(Double(budget)),
            "timeZone": .string(TimeZone.current.identifier)]
        if trigger == "schedule" {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm"
            body["schedule"] = .string(formatter.string(from: time))
        }
        if !model.isEmpty { body["model"] = .string(model) }
        Task {
            do {
                try await client.change("automate", body, at: revision)
                dismiss()
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
