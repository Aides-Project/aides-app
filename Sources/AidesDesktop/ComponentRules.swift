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
        Section {
            ForEach(client.rules, id: \.fieldID) { rule in
                VStack(alignment: .leading, spacing: 8) {
                    Text(rule.fieldName).desktopUIFont(.headline)
                    Text([L10n.lookup(rule.text("trigger").capitalized), rule.text("schedule"), rule.text("timeZone"),
                          L10n.lookup(rule.text("status").capitalized), (rule["spent"]?.printable ?? "0") + "/" + (rule["budget"]?.printable ?? "")].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                    let issue = client.bindings.first { $0.fieldID == rule.text("binding") }.flatMap { client.accountIssue(for:$0) }
                    if let issue { AccountAccessNotice(workspace:workspace,issue:issue,inSheet:true) }
                    let detail = details(rule)
                    if !detail.isEmpty {
                        Text(verbatim: detail).desktopUIFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let status = rule["delivery"]?.stringValue {
                        Text(L10n.lookup(status.capitalized))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                    if let guidance = RecordRuleGuidance.message(rule) {
                        Text(guidance).desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                    let sync = BackgroundReadDisclosure.status(rule)
                    if !sync.isEmpty {
                        Text(verbatim: sync.joined(separator:" · "))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                    if issue == nil, let result = rule["result"] {
                        DisclosureGroup(L10n.text("Result")) { Text(result.printable).textSelection(.enabled) }
                    }
                    HStack {
                        Button(L10n.text("Run now")) { manage(rule, "runRule", L10n.text("Run now")) }
                            .disabled(issue != nil || rule.text("trigger") == "record" || !rule.flag("enabled") || (rule["spent"]?.intValue ?? 0) >= (rule["budget"]?.intValue ?? 0))
                        Toggle(L10n.text("Enabled"), isOn: Binding(
                            get: { rule["configuredEnabled"]?.boolValue ?? rule.flag("enabled") },
                            set: { enabled in
                                manage(rule, "pauseRule", enabled ? L10n.text("Resume") : L10n.text("Pause"))
                            }
                        )).toggleStyle(.switch).disabled(!client.areaEnabled || rule.text("status") == "revoked" ||
                            (issue != nil && !rule.flag("configuredEnabled")))
                        Spacer()
                        Button(L10n.text("Remove"), role: .destructive) { manage(rule, "removeRule", L10n.text("Remove")) }
                    }
                }
            }
            Button(L10n.text("New automation…")) { adding = true }.disabled(!client.areaEnabled)
        } header: {
            DesktopSectionHeader(L10n.text("Automations"))
        }
        .sheet(isPresented: $adding) {
            ComponentRuleEditor(workspace: workspace, client: client, revision: revision)
        }
    }

    private func operationLabel(_ rule: ComponentJSON) -> String {
        let id = rule.text("operation")
        guard let binding = client.bindings.first(where: { $0.fieldID == rule.text("binding") }),
              binding["version"] == rule["bindingVersion"],
              let package = client.installations.first(where: { $0.fieldID == binding.text("installation") }),
              let connector = package["connectors"]?[binding.text("entry")],
              let operation = connector.items("operations").first(where: { $0.fieldID == id }) else { return id }
        return operation.permissionLabel
    }

    private func details(_ rule: ComponentJSON) -> String {
        var lines = RuleDisclosure.devices(rule) { workspace.deviceLabel($0) }
        if let binding = client.bindings.first(where: { $0.fieldID == rule.text("binding") }),
           rule["bindingVersion"] == binding["version"] {
            var scope = [binding.fieldName, operationLabel(rule)]
            if let account = client.connections.first(where: { $0.fieldID == binding.text("connection") }) {
                scope += [client.accountLabel(account), account.text("origin")]
            }
            if let dataset = client.datasets.first(where: { $0.fieldID == binding.text("dataset") }) {
                scope.append(dataset.fieldName)
            }
            if let model = workspace.state.models.first(where: { $0.id.uuidString == rule.text("model") }) {
                scope.append(model.name)
            }
            scope += binding.strings("resources")
            lines.append(scope.filter { !$0.isEmpty }.joined(separator:" · "))
        }
        return lines.joined(separator:"\n")
    }

    private func manage(_ rule: ComponentJSON, _ action: String, _ label: String) {
        let detail = details(rule)
        confirmation = .automation(name: rule.fieldName, detail: detail.isEmpty ? operationLabel(rule) : detail,
                                   button: label, destructive: action == "removeRule") {
            var payload: ComponentClient.Payload = ["rule": .string(rule.fieldID)]
            payload["ruleVersion"] = rule["version"]
            payload["workspaceID"] = client.catalog?["workspaceID"]
            if action == "runRule" { payload["requestID"] = .string(UUID().uuidString) }
            if action == "pauseRule" { payload["enabled"] = .bool(!(rule["configuredEnabled"]?.boolValue ?? rule.flag("enabled"))) }
            try await client.change(action, payload, at: revision)
        }
    }
}

extension ComponentConfirmation {
    /// A handoff and a direct edit use the same human-facing confirmation.
    /// Only their commit paths differ. A chat must answer its pending review.
    static func automation(name: String, detail: String, button: String, destructive: Bool = false,
                           perform: @escaping @MainActor () async throws -> Void) -> Self {
        Self(title: L10n.text("Automations"), summary: name + "\n" + detail,
             button: button, destructive: destructive, perform: perform)
    }
}

enum RuleDisclosure {
    static func devices(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language,
                        label: (UUID) -> String) -> [String] {
        func text(_ key: String) -> String { L10n.lookup(key, language:language) }
        var lines = [String]()
        for (field, title) in [("creator","Initiator"), ("approvedBy","Approved by"),
                               ("executor","Run on"), ("target","Notify on")] {
            guard let id = UUID(uuidString:rule.text(field)) else { continue }
            if field == "approvedBy", rule[field] == rule["creator"] { continue }
            lines.append(text(title) + " · " + label(id))
        }
        if rule.text("trigger") == "record" {
            if rule.flag("preview") { lines.append(text("Include record title in notifications")) }
            guard rule.flag("enabled") else { return lines }
            switch rule.text("permission") {
            case "authorized": break
            case "unavailable": lines.append(text("Open the packaged Aides app to configure desktop notifications."))
            case "denied": lines.append(text("On the receiving Mac, allow Aides under System Settings → Notifications."))
            default: lines.append(text("Open Aides on the receiving Mac and allow notifications when prompted."))
            }
        }
        return lines
    }
}

enum RecordRuleGuidance {
    static func message(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language) -> String? {
        guard rule.flag("enabled"), rule.text("trigger") == "record" else { return nil }
        if rule.text("status") == "exhausted" {
            return L10n.lookup("The reminder limit has been reached. To continue, remove this rule and authorize a new one.",language:language)
        }
        guard rule.flag("noUpcomingRecords") else { return nil }
        return L10n.lookup("No future reminders are scheduled. Open the component to review or extend your schedule.",language:language)
    }
}

enum BackgroundReadDisclosure {
    static func scope(_ binding: ComponentJSON, account: ComponentJSON?, input: ComponentJSON) -> [String] {
        var fields = [L10n.text("Read-only sync"), binding.fieldName]
        if let account {
            fields.append([account.fieldName, String(account.fieldID.prefix(8)), account.text("origin")]
                .filter { !$0.isEmpty }.joined(separator:" · "))
            let provider = binding.text("entry")
            if binding["connection"] == account["id"], binding["installation"] == account["installation"],
               account["entry"] == binding["entry"], binding.strings("operations").contains("refresh"),
               ComponentMailProfile.account(account)?.sending == false ||
                  MailOAuthProvider(rawValue:provider)?.matches(account) == true {
                let scopes = Set(account.strings("scopes"))
                for count in MailWidgetCounter.allCases where count.allowed(by:scopes) &&
                    (count == .snapshot || binding.strings("operations").contains(count.rawValue)) {
                    fields.append(count == .today ? count.label + " · " + TimeZone.current.identifier : count.label)
                }
            }
        }
        let resources = binding.strings("resources")
        if let resource = input["resource"]?.stringValue {
            fields.append(resource)
        } else if !resources.isEmpty {
            fields.append(resources.joined(separator:", "))
        }
        if input.objectValue?.keys.contains(where: { $0 != "resource" }) == true {
            fields.append(input.prettyJSON)
        }
        return fields.filter { !$0.isEmpty }
    }

    static func status(_ rule: ComponentJSON, at now: Date = .now,
                       language: AppLanguage = DesktopLocalization.shared.language) -> [String] {
        guard rule.flag("network") else { return [] }
        func label(_ key: String) -> String { L10n.lookup(key, language:language) }
        func date(_ timestamp: Int) -> String {
            let locale = language == .system ? Locale.autoupdatingCurrent : Locale(identifier:language.rawValue)
            return Date(timeIntervalSince1970:Double(timestamp)).formatted(
                Date.FormatStyle(date:.abbreviated,time:.shortened).locale(locale))
        }
        var fields = [String]()
        if let stamp = rule["lastRefresh"]?.intValue {
            fields.append(label("Last successful sync") + " " + date(stamp))
            if rule.flag("stale") { fields.append(label("Snapshot may be outdated")) }
        }
        if let pages = rule["pages"]?.intValue {
            fields.append(label(rule.flag("rebuilding") ? "Rebuilding snapshot" : "Pages saved") + " · " + String(pages))
        }
        let issue: String? = switch rule.text("issue") {
        case "conflict": "Sync conflict"
        case "invalid": "Invalid sync response"
        case "limit": "Sync limit reached"
        case "throttled": "Rate limited"
        case "unavailable": "Sync unavailable"
        case "unknown": "Unknown result"
        default: nil
        }
        if let issue { fields.append(label(issue)) }
        if let retry = rule["retryAfter"]?.intValue, Double(retry) > now.timeIntervalSince1970 {
            fields.append(label("Retry after") + " " + date(retry))
        }
        return fields
    }

    static func fields(_ execution: ComponentJSON, configuration: ComponentJSON?, input: ComponentJSON) -> [String] {
        let bound = Set(execution.strings("bind"))
        return execution.strings("query").compactMap { key in
            let value = bound.contains(key) ? configuration?[key] : (execution["fixed"]?[key] ?? input[key])
            return value.map { key + " = " + $0.printable }
        }
    }
}

private struct ComponentRuleEditor: View {
    private var weekdayNames: [String] {
        var calendar = Calendar.current
        calendar.locale = L10n.locale
        return calendar.weekdaySymbols
    }

    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var bindingID = ""
    @ViewState private var operation = ""
    @ViewState private var trigger = "manual"
    @ViewState private var time = Date()
    @ViewState private var weekday = 0
    @ViewState private var template: ComponentJSON?
    @ViewState private var model = ""
    @ViewState private var input = ComponentJSON.object([:])
    @ViewState private var budget = 1
    @ViewState private var notice = ""
    @ViewState private var showPreview = false
    @ViewState private var receiver: UUID?
    @ViewState private var supportsRemoteNotices: Bool?
    @ViewState private var network = false
    @ViewState private var error: String?

    private var receivingDevice: UUID? {
        let id = receiver ?? workspace.deviceID
        guard workspace.state.devices.contains(where: { $0.id == id }),
              supportsRemoteNotices == true || id == workspace.deviceID else { return nil }
        return id
    }

    private var choices: [ComponentJSON] {
        client.bindings.filter { $0.text("kind") == "connector" && $0.flag("enabled") &&
            $0.items("projects").isEmpty && client.accountIssue(for:$0) == nil }
    }
    private var binding: ComponentJSON? { choices.first { $0.fieldID == bindingID } }
    private var connector: ComponentJSON? {
        guard let binding else { return nil }
        return client.installations.first { $0.fieldID == binding.text("installation") }?["connectors"]?[binding.text("entry")]
    }
    private var operations: [ComponentJSON] {
        (connector?.items("operations") ?? []).filter {
            $0.strings("availability").contains("automation") && ($0.strings("effects") == ["read"] || $0["execution"]?["refresh"] == .bool(true) || HostCapability.isSync($0["execution"])) && binding?.strings("operations").contains($0.fieldID) == true
        }
    }
    private var notices:[ComponentJSON] {
        guard let e = selected?["execution"], e.text("action") == "list" else { return [] }
        return (connector?.items("notices") ?? []).filter {
            $0["collection"] == e["collection"] && (e["slot"] == nil || $0["slot"] == e["slot"])
        }
    }
    private var refresh: Bool { selected?["execution"]?["refresh"] == .bool(true) || HostCapability.isSync(selected?["execution"]) }
    private var modes: [String] {
        if refresh { return ["schedule"] }
        return ["manual","schedule","data","external"] + (notices.isEmpty ? [] : ["record"])
    }
    private var selected: ComponentJSON? { operations.first { $0.fieldID == operation } }

    var body: some View {
        VStack(alignment: .leading) {
            Text(L10n.text("Automations")).desktopUIFont(.title2)
            if let error { Text(error).foregroundStyle(DesktopWarning()) }
            Form {
                Section {
                    TextField("", text: $name).desktopInput(label: L10n.text("Name"))
                    Picker(L10n.text("Connector"), selection: $bindingID) {
                        Text(L10n.text("None")).tag("")
                        ForEach(choices, id: \.fieldID) { option in
                            let parts = [option.fieldName,client.bindingSource(option,workspace:workspace),
                                         String(option.fieldID.prefix(8))]
                            Text(verbatim:parts.filter { !$0.isEmpty }.joined(separator:" · ")).tag(option.fieldID)
                        }
                    }.onChange(of: bindingID) { operation = ""; input = .object([:]) }.desktopSelectionControl()
                    if let templates = connector?.items("automations"), !templates.isEmpty {
                        Menu(L10n.text("Start from a template")) {
                            ForEach(templates, id: \.fieldID) { item in
                                Button(item.fieldName) { use(item) }
                                    .disabled(!operations.contains { $0.fieldID == item.text("operation") })
                            }
                        }.desktopSelectionControl()
                    }
                    Picker(L10n.text("Operation"), selection: $operation) {
                        Text(L10n.text("None")).tag("")
                        ForEach(operations, id: \.fieldID) { Text($0.permissionLabel).tag($0.fieldID) }
                    }.onChange(of: operation) {
                        if template?.text("operation") != operation { input = .object([:]) }
                        template = nil
                        network = false
                        if !modes.contains(trigger) { trigger = modes[0] }
                        notice = notices.first?.fieldID ?? ""
                    }.desktopSelectionControl()
                    Picker(L10n.text("Trigger"), selection: $trigger) {
                        ForEach(modes, id: \.self) { Text(L10n.lookup($0.capitalized)).tag($0) }
                    }.desktopSelectionControl()
                    if refresh {
                        if let execution = selected?["execution"] {
                            if HostCapability.isSync(execution), let binding {
                                let account = client.connections.first { $0.fieldID == binding.text("connection") }
                                let scope = BackgroundReadDisclosure.scope(binding, account:account, input:input)
                                Text(verbatim: scope.joined(separator:"\n"))
                                    .desktopUIFont(.caption).textSelection(.enabled)
                                    .onChange(of:scope) { network = false }
                            } else {
                                Text(execution.text("url")).desktopUIFont(.caption)
                                Text(binding?.text("name") ?? "").desktopUIFont(.caption)
                                let fields = BackgroundReadDisclosure.fields(execution,configuration:binding?["configuration"],input:input)
                                Text(fields.joined(separator:"\n")).desktopUIFont(.caption).textSelection(.enabled)
                            }
                        }
                        Toggle(L10n.text("Allow background network reads"),isOn:$network).toggleStyle(.switch)
                            .onChange(of:input) { network = false }
                    }
                    if trigger == "record" {
                        Picker(L10n.text("Record"),selection:$notice) {
                            ForEach(notices,id: \.fieldID) { Text($0.fieldID).tag($0.fieldID) }
                        }.desktopSelectionControl()
                        if supportsRemoteNotices == true {
                            Picker(L10n.text("Notify on"), selection:Binding(
                                get:{ receivingDevice }, set:{ if let id = $0 { receiver = id; showPreview = false } }
                            )) {
                                if receivingDevice == nil { Text(L10n.text("Choose device")).tag(UUID?.none) }
                                ForEach(workspace.state.devices) { device in
                                    Text(verbatim:workspace.deviceLabel(device.id)).tag(Optional(device.id))
                                }
                            }.desktopSelectionControl()
                            Text(L10n.text("Open Aides on the receiving Mac and allow notifications when prompted."))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(L10n.text("Notify only on this device") + " · " + workspace.deviceLabel(workspace.deviceID))
                            if supportsRemoteNotices == false {
                                Text(L10n.text("Update the App Server to send notifications to another device."))
                                    .desktopUIFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Toggle(L10n.text("Include record title in notifications"),isOn:$showPreview).toggleStyle(.switch)
                        if let selected = notices.first(where: { $0.fieldID == notice }),
                           selected["timeField"] != nil || selected["zoneField"] != nil {
                            Text(L10n.text("Each record’s time and time zone take priority. The settings below fill in missing values."))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                        }
                        DatePicker(TimeZone.current.identifier,selection:$time,displayedComponents:.hourAndMinute)
                    }
                    if trigger == "schedule" {
                        DatePicker(TimeZone.current.identifier, selection: $time, displayedComponents: .hourAndMinute).desktopSelectionControl()
                        Picker(L10n.text("Repeat"), selection: $weekday) {
                            Text(L10n.text("Daily")).tag(0)
                            ForEach(1...7, id: \.self) { i in
                                Text(weekdayNames[i - 1]).tag(i)
                            }
                        }.desktopSelectionControl()
                    }
                    Stepper(L10n.text("Run limit \(budget)"), value: $budget, in: 1...100)
                    if !refresh && trigger != "record" { Picker(L10n.text("Model"), selection: $model) {
                        Text(L10n.text("None")).tag("")
                        ForEach(workspace.state.models.filter { $0.kind.isLocal && workspace.state.canUse($0, interactively: false) }) {
                            Text($0.name).tag($0.id.uuidString)
                        }
                    }.desktopSelectionControl() }
                }
                if trigger != "record", let schema = selected?["input"] { ComponentConfiguration(schema: schema, value: $input).id(operation) }
                Text(verbatim:L10n.text("Initiator") + " · " + workspace.deviceLabel(workspace.deviceID))
                    .desktopUIFont(.caption)
                Text(verbatim:L10n.text("Run on") + " · " + (workspace.files.board.host.map { workspace.deviceLabel($0) }
                    ?? L10n.text("Workspace host"))).desktopUIFont(.caption)
                Text(L10n.text("This permission applies to background runs, independently of your chats."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }.formStyle(.grouped)
            HStack {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.text("Authorize and enable")) { save() }
                    .disabled(name.trimmed.isEmpty || selected == nil || client.busy || (refresh && !network) || (trigger == "record" && (notice.isEmpty || receivingDevice == nil)))
            }
        }.padding().frame(width: 480, height: 500)
        .task {
            do { supportsRemoteNotices = try await client.request("revision").flag("remoteNotifications") }
            catch is CancellationError { return }
            catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    private func use(_ item: ComponentJSON) {
        template = item
        operation = item.text("operation")
        name = item.fieldName
        input = item["input"]?.objectValue.map(ComponentJSON.object) ?? .object([:])
        let mode = item.text("trigger")
        trigger = ["schedule", "data", "external"].contains(mode) ? mode : "manual"
        weekday = min(max(0, item["weekday"]?.intValue ?? 0), 7)
        let parts = item.text("schedule").split(separator: ":").compactMap { Int($0) }
        if parts.count == 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) {
            time = Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: Date()) ?? Date()
        }
        // Defaults cannot select a model, raise the limit or change the account.
        model = ""
        budget = 1
    }

    private func save() {
        var body: ComponentClient.Payload = ["binding": .string(bindingID), "name": .string(name.trimmed),
            "trigger": .string(trigger), "operation": .string(operation), "input": input, "budget": .number(Double(budget)),
            "timeZone": .string(TimeZone.current.identifier)]
        body["workspaceID"] = client.catalog?["workspaceID"]
        if let host = workspace.files.board.host { body["expectedHost"] = .string(host.uuidString) }
        if trigger == "schedule" {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm"
            body["schedule"] = .string(formatter.string(from: time))
            if weekday > 0 { body["weekday"] = .number(Double(weekday)) }
        }
        if refresh { body["network"] = .bool(network) }
        else if trigger == "record" {
            guard let target = receivingDevice else { return }
            let parts = Calendar.current.dateComponents([.hour,.minute],from:time)
            body["input"] = .object([:])
            body["notice"] = .string(notice)
            body["time"] = .string(String(format:"%02d:%02d",parts.hour ?? 9,parts.minute ?? 0))
            body["target"] = .string(target.uuidString)
            body["preview"] = .bool(showPreview)
        } else if !model.isEmpty { body["model"] = .string(model) }
        Task {
            do {
                if trigger == "record", receivingDevice == workspace.deviceID { await RecordNotifications.shared.authorize() }
                try await client.change("automate", body, at: revision)
                if trigger == "record" { NotificationCenter.default.post(name:RecordNotifications.enabled,object:nil) }
                dismiss()
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
