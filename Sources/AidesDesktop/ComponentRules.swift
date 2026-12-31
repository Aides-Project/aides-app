import AidesCore
import SwiftUI

/// The stored grant is immutable. Editing its enabled state must not
/// accidentally reauthorize an expired binding or reset a spent budget.
enum AreaRulePolicy {
    static func configured(_ rule: ComponentJSON) -> Bool {
        rule["configuredEnabled"]?.boolValue ?? rule.flag("enabled")
    }

    static func availableBudget(_ rule: ComponentJSON) -> Bool {
        (rule["spent"]?.intValue ?? 0) < (rule["budget"]?.intValue ?? 0)
    }

    static func canRun(_ rule: ComponentJSON, area: Bool, issue: Bool) -> Bool {
        area && !issue && rule.flag("enabled") && configured(rule) && availableBudget(rule) &&
        rule.text("trigger") != "record" && ["ready", "completed", "failed"].contains(rule.text("status"))
    }

    static func canToggle(_ rule: ComponentJSON, area: Bool, issue: Bool) -> Bool {
        area && rule.text("status") != "revoked" && (configured(rule) || (!issue && availableBudget(rule)))
    }

    static func schedule(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let mode = rule.text("trigger")
        var parts = [L10n.lookup(mode.capitalized, language: language)]
        if mode == "schedule" {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = language == .system ? .autoupdatingCurrent : Locale(identifier: language.rawValue)
            if let weekday = rule["weekday"]?.intValue, (1...7).contains(weekday) {
                parts.append(calendar.weekdaySymbols[weekday - 1])
            } else if rule["weekday"] == nil {
                parts.append(L10n.lookup("Daily", language: language))
            }
        }
        guard mode == "schedule" || mode == "record" else { return parts[0] }
        if mode == "schedule", parts.count > 1 { parts.removeFirst() }
        parts.append(rule.text("schedule"))
        if !rule.text("timeZone").isEmpty { parts.append("(" + rule.text("timeZone") + ")") }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func modes(refresh: Bool, hasDataset: Bool, hasNotices: Bool) -> [String] {
        if refresh { return ["schedule"] }
        return ["manual", "schedule"] + (hasDataset ? ["data"] : []) + ["external"] + (hasNotices ? ["record"] : [])
    }

    static func operations(_ binding: ComponentJSON, connector: ComponentJSON?) -> [ComponentJSON] {
        let allowed = Set(binding.strings("operations"))
        return (connector?.items("operations") ?? []).filter {
            $0.strings("availability").contains("automation") && allowed.contains($0.fieldID) &&
            ($0.strings("effects") == ["read"] || $0["execution"]?["refresh"] == .bool(true) || HostCapability.isSync($0["execution"]))
        }
    }

    static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmed
        return (1...80).contains(trimmed.count) && trimmed.utf8.count <= 320
    }

    // Match AutomationRule's encoded input limit and strict object keys.
    // Keep rejected values visible until the author changes the selection.
    @MainActor static func inputIssue(_ input: ComponentJSON, schema: ComponentJSON) -> String? {
        guard let bytes = try? JSONEncoder().encode(input), bytes.count <= 16_384 else {
            return ccText("Shorten the inputs to fit 16 KB.", "请将输入缩短至 16 KB 以内。")
        }
        if let fields = input.objectValue, schema["properties"] != nil || schema["additionalProperties"] == .bool(false),
           fields.keys.contains(where: { schema["properties"]?[$0] == nil }) {
            return ccText("This template has outdated fields. Choose another template or reselect the operation.",
                          "模板中的部分字段已失效，请改用其他模板或重新选择操作。")
        }
        return nil
    }

    @MainActor static func sources(in client: ComponentClient) -> [ComponentJSON] {
        guard client.areaEnabled, client.area != nil, client.project == nil else { return [] }
        return client.bindings.filter { binding in
            guard binding.text("kind") == "connector", binding.flag("enabled"), binding.items("projects").isEmpty,
                  client.accountIssue(for: binding) == nil,
                  let package = client.installations.first(where: { $0.fieldID == binding.text("installation") }),
                  package.canJoinArea, client.isMember(package), client.canUseComponents(for: package),
                  binding["connection"]?.stringValue == nil || client.accountStatus(binding.text("connection")) == .active
            else { return false }
            return !operations(binding, connector: package["connectors"]?[binding.text("entry")]).isEmpty
        }
    }
}

struct ComponentRules: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @ViewState private var adding: AreaDataScope?
    var selection: Binding<String?>? = nil
    @ViewState private var localSelection: String?
    private var selected: String? {
        get { (selection ?? $localSelection).wrappedValue }
        nonmutating set { (selection ?? $localSelection).wrappedValue = newValue }
    }

    private var scope: AreaDataScope? { AreaDataScope(workspace, client: client, revision: revision) }
    private var areaName: String { workspace.state.areas.first { $0.id == client.area }?.name ?? "" }
    private var rules: [ComponentJSON] {
        client.rules.sorted { $0.fieldName == $1.fieldName ? $0.fieldID < $1.fieldID :
            $0.fieldName.localizedStandardCompare($1.fieldName) == .orderedAscending }
    }

    private var verified: Bool { scope != nil && client.catalog?["rules"]?.arrayValue != nil }

    var body: some View {
        let current = verified ? selected.flatMap { key in client.rules.first { $0.fieldID == key } } : nil
        let covered = adding != nil || current != nil
        ZStack {
            Form {
                if verified {
                    Section {
                        actions
                        ForEach(rules, id: \.fieldID) { rule in
                            row(AutomationPresentation(rule, client: client))
                        }
                    }
                }
            }
            .formStyle(.desktopSettings).componentSettingsStyle()
            .disabled(covered)
            .opacity(covered ? 0 : 1)
            .accessibilityHidden(covered)
            .managementFocusRestore(coveredBy: covered)
            if let adding {
                ComponentRuleEditor(workspace: workspace, client: client, pin: adding) { self.adding = nil }
            } else if let current {
                review(current)
            }
        }
        .safeAreaInset(edge: .top) {
            if adding == nil, error != nil || !verified {
                SettingsPairLayout {
                    Text(verbatim: error ?? ccText("Couldn’t verify automations with the workspace host.",
                                                    "无法向工作区主机核实自动化规则。"))
                        .foregroundStyle(DesktopWarning()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.text("Reload")) {
                        error = nil
                        Task { await client.refresh(force: true) }
                    }.buttonStyle(.desktopFlat)
                }.padding(12)
            }
        }
        .onChange(of: current?.fieldID, initial: true) { if verified, current == nil { selected = nil } }
        .onChange(of: ChatSession(workspace)) { adding = nil; selected = nil }
    }

    private var actions: some View {
        let canCreate = !AreaRulePolicy.sources(in: client).isEmpty
        return SettingsPairLayout {
            VStack(alignment: .leading, spacing: 4) {
                DesktopSectionHeader(ccText("Rules", "规则"))
                if !client.areaEnabled || (!canCreate && client.members.contains(where: { client.isPaused($0) })) {
                    Text(verbatim: ComponentClient.hostUpdateHint).foregroundStyle(DesktopSecondary())
                } else if !canCreate {
                    Text(ccText("In Components, enable a source that supports automation.",
                                "请在“组件”中启用支持自动化的来源。")).foregroundStyle(DesktopSecondary())
                } else if rules.isEmpty {
                    Text(L10n.text("No automations in this Area.")).foregroundStyle(DesktopSecondary())
                }
            }
            if canCreate {
                Button(L10n.text("New automation…")) { error = nil; adding = scope }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("area-automation-new")
            }
        }
    }

    private func title(_ rule: ComponentJSON) -> String {
        ComponentConfiguration.choiceLabel(rule, in: client.rules)
    }

    private func row(_ display: AutomationPresentation) -> some View {
        let rule = display.rule
        return HStack(alignment: .top, spacing: 16) {
            Button { selected = rule.fieldID; error = nil } label: {
                VStack(alignment: .leading, spacing: 4) {
                    summary(display, compact: true)
                    HStack(spacing: 4) {
                        Text(verbatim: ccText("Results and history", "结果与运行记录"))
                        Image(systemName: "chevron.forward").accessibilityHidden(true)
                    }
                    .desktopUIFont(.callout).foregroundStyle(.tint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("area-automation-" + rule.fieldID)
            .focusable(true, interactions: .activate)
            .onKeyPress(.return) { selected = rule.fieldID; error = nil; return .handled }
            toggle(display, compact: true)
        }
    }

    private func toggle(_ display: AutomationPresentation, compact: Bool) -> some View {
        let rule = display.rule
        return Toggle(L10n.text("Enabled"), isOn: Binding(
            get: { AreaRulePolicy.configured(rule) },
            set: { enabled in
                guard enabled != AreaRulePolicy.configured(rule) else { return }
                manage(rule, "pauseRule", enabled ? L10n.text("Resume") : L10n.text("Pause"))
            }
        ))
        .toggleStyle(.switch)
        .labelsHidden()
        .accessibilityLabel(title(rule))
        .accessibilityHint(AreaRulePolicy.configured(rule) ? L10n.text("Pause") : L10n.text("Resume"))
        .disabled(!display.canToggle)
        .accessibilityIdentifier(compact ? "area-automation-toggle-" + rule.fieldID : "area-automation-toggle")
    }

    private func summary(_ display: AutomationPresentation, compact: Bool) -> some View {
        let rule = display.rule
        return VStack(alignment: .leading, spacing: 4) {
            ComponentSettingText(title(rule), compact ? .name : .group)
            if ["failed", "interrupted", "revoked"].contains(rule.text("status")) {
                Label(display.status, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DesktopWarning())
            } else {
                Text(verbatim: display.status).foregroundStyle(DesktopSecondary())
            }
            if let issue = display.blockage, (compact || display.accountIssue == nil),
               !compact || client.areaEnabled {
                Text(verbatim: issue).foregroundStyle(DesktopWarning())
            } else if let warning = RuleDisclosure.notificationIssue(rule) {
                Text(verbatim: warning).foregroundStyle(DesktopWarning())
            }
            if rule.text("status") == "interrupted" {
                Text(ccText("Check the last result before resuming. Interrupted work won’t be replayed.",
                            "恢复前请核对上次结果。中断的任务不会补跑。"))
                    .foregroundStyle(DesktopWarning())
            }
            if let guidance = RecordRuleGuidance.message(rule) {
                Text(guidance).foregroundStyle(DesktopSecondary())
            } else if !AreaRulePolicy.availableBudget(rule), !["revoked", "running", "queued"].contains(rule.text("status")) {
                Text(ccText("Run limit reached. Authorize a new rule to continue.", "已用完运行次数。继续运行需授权新规则。"))
                    .foregroundStyle(DesktopSecondary())
            }
            if let next = display.next {
                Text(verbatim: ccText("Next run: ", "下次运行：") + next).monospacedDigit()
            } else if compact {
                ComponentSettingText(AreaRulePolicy.schedule(rule), .detail).monospacedDigit()
            }
            if rule.flag("network") {
                let warnings = BackgroundReadDisclosure.warnings(rule)
                ForEach(warnings, id: \.self) { Text(verbatim: $0).foregroundStyle(DesktopWarning()) }
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    func review(_ rule: ComponentJSON) -> some View {
        let display = AutomationPresentation(rule, client: client)
        return VStack(alignment: .leading, spacing: 0) {
            Button { selected = nil } label: { Label(L10n.text("Automations"), systemImage: "chevron.left") }
                .buttonStyle(.desktopFlat)
                .padding(14).accessibilityIdentifier("area-automation-back")
            Form {
                Section {
                    HStack(alignment: .top, spacing: 16) {
                        summary(display, compact: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        toggle(display, compact: false)
                    }
                    if let issue = display.accountIssue { AccountAccessNotice(workspace: workspace, issue: issue) }
                    ruleValue(L10n.text("Trigger"), AreaRulePolicy.schedule(rule), .date)
                    ruleValue(L10n.text("Runs used"), budget(rule), .number)
                    if rule.text("trigger") != "record" {
                        Button(L10n.text("Run now")) { manage(rule, "runRule", L10n.text("Run now")) }
                            .buttonStyle(.desktopFlat)
                            .disabled(!display.canRun)
                            .accessibilityIdentifier("area-automation-run")
                    }
                }
                results(display)
                Section {
                    if let binding = display.binding {
                        SettingsDetail(L10n.text("Source"), value: ComponentConfiguration.choiceLabel(binding, in: client.bindings))
                        if let current = reviewedOperation(rule) {
                            ComponentSettingRow(L10n.text("Operation")) {
                                VStack(alignment: .leading, spacing: 4) {
                                    ComponentSettingText(current.title)
                                    if let detail = current.detail { ComponentSettingText(detail, .detail) }
                                }.textSelection(.enabled)
                            }
                        } else {
                            SettingsDetail(L10n.text("Operation"), value: rule.text("operation"))
                        }
                    } else {
                        SettingsDetail(L10n.text("Source"), value: L10n.text("Unavailable"))
                    }
                    Text(verbatim: details(rule, includeSource: false)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.text("Pausing clears queued runs. To change the source, action or schedule, authorize a new rule."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                } header: { DesktopSectionHeader(L10n.text("Background access")) }
                Section {
                    Button(ccText("Remove rule…", "移除规则…"), role: .destructive) { manage(rule, "removeRule", L10n.text("Remove")) }
                        .buttonStyle(.desktopFlat)
                        .accessibilityIdentifier("area-automation-remove")
                }
            }.formStyle(.desktopSettings).componentSettingsStyle()
        }.onExitCommand { selected = nil }
    }

    private func ruleValue(_ title: String, _ value: String, _ role: ComponentSettingText.Role) -> some View {
        ComponentSettingRow(title) {
            ComponentSettingText(value, role).textSelection(.enabled)
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private func results(_ display: AutomationPresentation) -> some View {
        let rule = display.rule
        Section {
            if let delivery = rule["delivery"]?.stringValue {
                SettingsDetail(ccText("Notification", "通知"), value: L10n.lookup(delivery.capitalized))
            }
            if display.blockage == nil, rule.flag("enabled"), let result = rule["result"], result != .null {
                if let text = result.stringValue, !text.isEmpty {
                    Text(verbatim: text).textSelection(.enabled)
                } else {
                    DisclosureGroup(ccText("View raw result", "查看原始结果")) {
                        Text(verbatim: result.prettyJSON).desktopCodeFont().textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if rule.text("trigger") == "record", rule["delivery"] == nil {
                Text(ccText("No delivery details are available.", "当前无法查看通知投递明细。"))
                    .foregroundStyle(DesktopSecondary())
            }
            let runs = rule.items("recentRuns")
            if !runs.isEmpty {
                DisclosureGroup {
                    ForEach(runs.indices, id: \.self) { index in
                        let run = runs[index]
                        if let start = run["started"]?.intValue {
                            SettingsPairLayout(stackedSpacing: 8) {
                                ComponentSettingText(AutomationPresentation.runStatus(run.text("status")))
                                ComponentSettingText(AutomationPresentation.timestamp(start, zone: rule.text("timeZone")), .detail)
                                    .monospacedDigit().textSelection(.enabled)
                            }.accessibilityElement(children: .combine)
                        }
                    }
                } label: {
                    ComponentDisclosureLabel(ccText("View runs", "查看运行记录"), summary: String(runs.count))
                }
                .componentDisclosure(identifier: "area-automation-history")
            } else if rule.text("trigger") != "record" {
                Text(rule["spent"]?.intValue == 0
                    ? ccText("No runs yet.", "尚未运行。")
                    : ccText("No detailed run history is available.", "当前无法查看运行明细。"))
                    .foregroundStyle(DesktopSecondary())
            }
            let diagnostics = BackgroundReadDisclosure.progress(rule)
            if !diagnostics.isEmpty {
                DisclosureGroup(ccText("View sync details", "查看同步详情")) {
                    ForEach(diagnostics, id: \.self) { Text(verbatim: $0).textSelection(.enabled) }
                }
            }
        } header: { DesktopSectionHeader(ccText("Results and history", "结果与运行记录")) }
    }

    private func budget(_ rule: ComponentJSON) -> String {
        (rule["spent"]?.printable ?? "–") + "/" + (rule["budget"]?.printable ?? "–")
    }

    private func reviewedOperation(_ rule: ComponentJSON) -> DesktopOption<String>? {
        guard let binding = client.bindings.first(where: { $0.fieldID == rule.text("binding") }),
              binding["version"] == rule["bindingVersion"],
              let source = AreaRuleSource(binding: binding, installations: client.installations),
              let operation = source.connector.items("operations").first(where: { $0.fieldID == rule.text("operation") })
        else { return nil }
        return source.option(operation)
    }

    private func details(_ rule: ComponentJSON, includeSource: Bool = true) -> String {
        var lines = RuleDisclosure.devices(rule, includeWarning: includeSource) { workspace.deviceLabel($0) }
        if rule["executor"]?.stringValue == nil {
            lines.append(AreaDataReview.field(L10n.text("Workspace host"), workspace.componentHostName))
        }
        if let binding = client.bindings.first(where: { $0.fieldID == rule.text("binding") }),
           rule["bindingVersion"] == binding["version"] {
            if includeSource {
                let name = ComponentConfiguration.choiceLabel(binding, in: client.bindings)
                lines.append(AreaDataReview.field(L10n.text("Source"), name))
                if let selected = reviewedOperation(rule) {
                    lines.append(selected.title)
                    if let detail = selected.detail { lines.append(detail) }
                } else {
                    lines.append(rule.text("operation"))
                }
            }
            if let account = client.connections.first(where: { $0.fieldID == binding.text("connection") }) {
                lines.append(AreaDataReview.field(L10n.text("Account"), client.accountLabel(account)))
                lines.append(account.text("origin"))
            }
            if let dataset = client.datasets.first(where: { $0.fieldID == binding.text("dataset") }) {
                let name = ComponentConfiguration.choiceLabel(dataset, in: client.datasets)
                lines.append(AreaDataReview.field(L10n.text("Dataset"), name))
            }
            if let id = rule["model"]?.stringValue {
                let name = workspace.state.models.first { $0.id.uuidString == id }?.localPickerName
                lines.append(AreaDataReview.field(L10n.text("Model"), name ?? L10n.text("Unavailable")))
            }
            lines += binding.strings("resources")
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func manage(_ rule: ComponentJSON, _ action: String, _ label: String) {
        guard verified, let scope, confirmation == nil, !client.busy else { return }
        let display = AutomationPresentation(rule, client: client)
        var lines = [AreaDataReview.field(L10n.text("Area"), areaName),
                     AreaRulePolicy.schedule(rule), AreaDataReview.field(L10n.text("Runs used"), budget(rule)),
                     details(rule)]
        switch action {
        case "pauseRule" where display.canToggle:
            lines.append(AreaRulePolicy.configured(rule)
                ? ccText("Pausing keeps the rule and its run count. It clears queued runs and the saved result.",
                         "暂停会保留规则和已用次数，清除排队任务和已保存的结果。")
                : L10n.text("Resuming authorizes background runs again."))
        case "removeRule":
            lines.append(ccText("This permanently removes this rule, its queue, history and saved result on all devices.",
                                "所有设备都将永久移除此规则、排队任务、运行记录和已保存的结果。"))
        case "runRule" where display.canRun:
            lines.append(ccText("Starting this run uses one of the remaining runs, even if it fails.",
                                "本次任务开始运行后将消耗一次额度，即使运行失败。"))
        default: return
        }
        if action == "runRule" || (action == "pauseRule" && !AreaRulePolicy.configured(rule)) {
            lines.append(AreaDataReview.field(ccText("Confirmed by", "本次确认设备"), workspace.deviceLabel(workspace.deviceID)))
        }
        if rule.text("status") == "running" {
            lines.append(ccText("Work already sent can’t be recalled.", "已经发出的操作无法撤回。"))
        }
        confirmation = .automation(name: AreaDataReview.field(L10n.text("Rule"), title(rule)),
                                   detail: lines.joined(separator: "\n"),
                                   button: label, destructive: action == "removeRule") {
            try scope.check(workspace, client: client)
            guard client.rules.contains(rule) else { throw ServerError.response(status: 409, message: "Reload before saving.") }
            var payload: ComponentClient.Payload = ["rule": .string(rule.fieldID)]
            payload["ruleVersion"] = rule["version"]
            payload["workspaceID"] = client.catalog?["workspaceID"]
            if action == "runRule" {
                payload["requestID"] = .string(UUID().uuidString)
                payload["reviewedSpent"] = rule["spent"]
            }
            if action == "pauseRule" { payload["enabled"] = .bool(!AreaRulePolicy.configured(rule)) }
            let response: ComponentJSON
            do {
                response = try await client.change(action, payload, at: revision)
            } catch {
                guard scope.session == ChatSession(workspace) else { return }
                throw ServerError.response(status: 409, message: L10n.error(error.localizedDescription) + "\n" +
                    ccText("Check the current rule and run history before trying again.",
                           "请先核对当前规则和运行记录，再决定是否重试。"))
            }
            guard scope.session == ChatSession(workspace), client.catalog?["rules"]?.arrayValue != nil else {
                throw ServerError.invalidResponse
            }
            let current = client.rules.first { $0.fieldID == rule.fieldID }
            switch action {
            case "pauseRule":
                guard let current, AreaRulePolicy.configured(current) != AreaRulePolicy.configured(rule) else {
                    throw ServerError.invalidResponse
                }
            case "removeRule":
                guard current == nil else { throw ServerError.invalidResponse }
            default:
                guard ["queued", "duplicate"].contains(response.text("status")) else { throw ServerError.invalidResponse }
            }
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
    static func notificationIssue(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language) -> String? {
        guard rule.flag("enabled"), rule.text("trigger") == "record" else { return nil }
        switch rule.text("permission") {
        case "authorized": return nil
        case "unavailable": return L10n.lookup("Open the packaged Aides app to configure desktop notifications.", language: language)
        case "denied": return L10n.lookup("On the receiving Mac, allow Aides under System Settings → Notifications.", language: language)
        default: return L10n.lookup("Open Aides on the receiving Mac and allow notifications when prompted.", language: language)
        }
    }

    static func devices(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language,
                        includeWarning: Bool = true, label: (UUID) -> String) -> [String] {
        func text(_ key: String) -> String { L10n.lookup(key, language:language) }
        var lines = [String]()
        for (field, title) in [("creator","Initiator"), ("approvedBy","Approved by"),
                               ("executor","Run on"), ("target","Notify on")] {
            guard let id = UUID(uuidString:rule.text(field)) else { continue }
            if field == "approvedBy", rule[field] == rule["creator"] { continue }
            lines.append(text(title) + (language.resolved == .simplifiedChinese ? "：" : ": ") + label(id))
        }
        if rule.text("trigger") == "record" {
            if rule.flag("preview") { lines.append(text("Include record title in notifications")) }
            if includeWarning, let warning = notificationIssue(rule, language: language) { lines.append(warning) }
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
    static func scope(_ binding: ComponentJSON, account: ComponentJSON?, input: ComponentJSON, accountName: String? = nil) -> [String] {
        var fields = [L10n.text("Read-only sync"), binding.fieldName]
        if let account {
            fields += [accountName ?? account.fieldName, account.text("origin")]
            let provider = binding.text("entry")
            if binding["connection"] == account["id"], binding["installation"] == account["installation"],
               account["entry"] == binding["entry"], binding.strings("operations").contains("refresh"),
               ComponentMailProfile.account(account)?.sending == false ||
                  MailOAuthProvider(rawValue:provider)?.matches(account) == true {
                let scopes = Set(account.strings("scopes"))
                for count in MailWidgetCounter.allCases where count.allowed(by:scopes) &&
                    (count == .snapshot || binding.strings("operations").contains(count.rawValue)) {
                    fields.append(count == .today ? count.label + " (" + TimeZone.current.identifier + ")" : count.label)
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
        progress(rule, language: language) + warnings(rule, at: now, language: language)
    }

    static func progress(_ rule: ComponentJSON, language: AppLanguage = DesktopLocalization.shared.language) -> [String] {
        guard rule.flag("network") else { return [] }
        func label(_ key: String) -> String { L10n.lookup(key, language: language) }
        var fields = [String]()
        if let stamp = rule["lastRefresh"]?.intValue {
            fields.append(label("Last successful sync") + " " + date(stamp, language))
        }
        if let pages = rule["pages"]?.intValue {
            fields.append(label(rule.flag("rebuilding") ? "Rebuilding snapshot" : "Pages saved") + (language.resolved == .simplifiedChinese ? "：" : ": ") + String(pages))
        }
        return fields
    }

    private static func date(_ timestamp: Int, _ language: AppLanguage) -> String {
        let locale = language == .system ? Locale.autoupdatingCurrent : Locale(identifier: language.rawValue)
        return AutomationPresentation.timestamp(timestamp, zone: TimeZone.current.identifier, locale: locale)
    }

    static func warnings(_ rule: ComponentJSON, at now: Date = .now,
                         language: AppLanguage = DesktopLocalization.shared.language) -> [String] {
        guard rule.flag("network") else { return [] }
        func label(_ key: String) -> String { L10n.lookup(key, language: language) }
        var fields = [String]()
        if rule["lastRefresh"]?.intValue != nil, rule.flag("stale") {
            fields.append(label("Snapshot may be outdated"))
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
            fields.append(label("Retry after") + " " + date(retry, language))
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

/// An operation ID is unique only within its connector. Resolve the input
/// schema and its translated labels from the same selected installation.
struct AreaRuleSource {
    let connector: ComponentJSON
    let copy: ComponentCopy

    init?(binding: ComponentJSON, installations: [ComponentJSON]) {
        guard let item = installations.first(where: { $0.fieldID == binding.text("installation") }),
              let connector = item["connectors"]?[binding.text("entry")] else { return nil }
        self.connector = connector
        self.copy = item.componentCopy
    }

    func option(_ operation: ComponentJSON) -> DesktopOption<String> {
        let title = operation.updating("name", .string(copy.resolve(operation.fieldName))).permissionName
        let effects = operation.permissionDetail
        return DesktopOption(operation.fieldID, title, detail: effects.isEmpty ? nil : effects)
    }

    // A rule operates on one existing binding. Only show choices that are
    // already part of that binding, never the entire catalog of accounts.
    @MainActor static func references(for binding: ComponentJSON, in client: ComponentClient) -> [String: [ComponentJSON]] {
        let account = client.availableAccounts.filter { $0["id"] == binding["connection"] && !$0.fieldID.isEmpty }
            .map { $0.updating("name", .string(client.accountLabel($0))) }
        let datasets = client.datasets.filter { $0["id"] == binding["dataset"] && !$0.fieldID.isEmpty }
        let resources = binding.strings("resources").map { ComponentJSON.object(["id": .string($0)]) }
        return ["account": account, "credential": account, "connection": account,
                "dataset": datasets, "resource": resources]
    }

    @MainActor func configuration(_ schema: ComponentJSON, value: Binding<ComponentJSON>,
                                  references: [String: [ComponentJSON]] = [:]) -> ComponentConfiguration {
        // Changing the trigger can hide and reveal the same draft. Its initial
        // values are set only when an operation or a template is chosen.
        ComponentConfiguration(schema: schema, value: value, references: references, copy: copy, applyInitialDefaults: false)
    }
}

struct ComponentRuleEditor: View {
    private var weekdayNames: [String] {
        var calendar = Calendar.current
        calendar.locale = L10n.locale
        return calendar.weekdaySymbols
    }

    let workspace: Workspace
    let client: ComponentClient
    let pin: AreaDataScope
    let close: () -> Void
    @ViewState private var renewed: AreaDataScope?
    @ViewState private var saving = false
    @ViewState private var discard = false
    @ViewState private var name = ""
    @ViewState private var bindingID = ""
    @ViewState private var operation = ""
    @ViewState private var trigger = "manual"
    @ViewState private var time = Date()
    @ViewState private var draftClock = AutomationDraftClock(zone: .current)
    @ViewState private var scheduleDraft = ScheduleDraft()
    @FocusState private var editingName: Bool
    @ViewState private var weekday = 0
    @ViewState private var model = ""
    @ViewState private var input = ComponentJSON.object([:])
    @ViewState private var budget = 1
    @ViewState private var notice = ""
    @ViewState private var showPreview = false
    @ViewState private var receiver: UUID?
    @ViewState private var supportsRemoteNotices: Bool?
    @ViewState private var noticeError: String?
    @ViewState private var noticeAttempt = 0
    @ViewState private var network = false
    @ViewState private var error: String?

    private var receivingDevice: UUID? {
        let id = receiver ?? workspace.deviceID
        guard workspace.state.devices.contains(where: { $0.id == id }),
              supportsRemoteNotices == true || id == workspace.deviceID else { return nil }
        return id
    }

    private var choices: [ComponentJSON] { AreaRulePolicy.sources(in: client) }
    private var binding: ComponentJSON? { choices.first { $0.fieldID == bindingID } }
    private var source: AreaRuleSource? {
        binding.flatMap { AreaRuleSource(binding: $0, installations: client.installations) }
    }
    private var connector: ComponentJSON? { source?.connector }
    private var operations: [ComponentJSON] {
        binding.map { AreaRulePolicy.operations($0, connector: connector) } ?? []
    }
    private var notices:[ComponentJSON] {
        guard let e = selected?["execution"], e.text("action") == "list" else { return [] }
        return (connector?.items("notices") ?? []).filter {
            $0["collection"] == e["collection"] && (e["slot"] == nil || $0["slot"] == e["slot"])
        }
    }
    private var refresh: Bool { selected?["execution"]?["refresh"] == .bool(true) || HostCapability.isSync(selected?["execution"]) }
    private var modes: [String] {
        AreaRulePolicy.modes(refresh: refresh, hasDataset: binding?["dataset"]?.stringValue != nil, hasNotices: !notices.isEmpty)
    }
    private var selected: ComponentJSON? { operations.first { $0.fieldID == operation } }

    private var references: [String: [ComponentJSON]] {
        binding.map { AreaRuleSource.references(for: $0, in: client) } ?? [:]
    }

    private var dirty: Bool { !name.isEmpty || !bindingID.isEmpty || !operation.isEmpty }
    private var current: AreaDataScope? { AreaDataScope(workspace, client: client, revision: client.revision ?? -1) }
    private var approvedScope: AreaDataScope { renewed ?? pin }
    private var stale: Bool { current != approvedScope }
    private var canSave: Bool {
        guard !saving, !stale, client.areaEnabled, !client.busy, AreaRulePolicy.validName(name),
              binding != nil, selected != nil, modes.contains(trigger), !refresh || network else { return false }
        if trigger == "schedule", scheduleDraft.preview(weekday: weekday) == nil { return false }
        if trigger == "record" {
            return supportsRemoteNotices != nil && notices.contains { $0.fieldID == notice } && receivingDevice != nil
        }
        if let schema = selected?["input"] {
            guard AreaRulePolicy.inputIssue(input, schema: schema) == nil,
                  ComponentConfiguration.validFields(schema: schema, value: input),
                  ComponentConfiguration.validReferences(schema: schema, value: input, references: references) else { return false }
        }
        return model.isEmpty || workspace.state.models.contains {
            $0.id.uuidString == model && $0.kind.isLocal && workspace.state.canUse($0, interactively: false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if let error { Text(verbatim: error).foregroundStyle(DesktopWarning()).textSelection(.enabled) }
                if stale {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.text("The workspace changed. Check the source and permissions before enabling this rule."))
                            .foregroundStyle(DesktopWarning())
                        Button(L10n.text("Review changes")) {
                            guard let current, current.session == pin.session, current.workspaceID == pin.workspaceID else { return }
                            renewed = current
                            network = false
                            showPreview = false
                            supportsRemoteNotices = nil
                            error = nil
                        }
                    }
                }
                sourceSection
                if binding != nil, selected != nil {
                    triggerSection
                    if trigger != "record", let source, let schema = selected?["input"] {
                        source.configuration(schema, value: $input, references: references).id(operation)
                        if let issue = AreaRulePolicy.inputIssue(input, schema: schema) {
                            Text(verbatim: issue).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                    }
                    accessSection
                }
            }
            .formStyle(.desktopSettings).componentSettingsStyle()
            .disabled(saving)
            Divider()
            SettingsActions(alignment: .trailing) {
                if trigger == "schedule", selected != nil {
                    runLimit.disabled(saving)
                }
                Button(L10n.text("Cancel"), action: cancel)
                    .disabled(saving).accessibilityIdentifier("area-automation-cancel")
                Button(L10n.text("Authorize and enable"), action: save)
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!canSave).accessibilityIdentifier("area-automation-save")
            }.padding(12)
        }
        .preference(key: SettingsDraftKey.self, value: dirty)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: saving || discard) }
        .onExitCommand {
            guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            cancel()
        }
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"), role: .destructive, action: close)
        }
        .onChange(of: binding) { old, new in
            guard old != nil, old != new, !saving else { return }
            // Never carry approval or private inputs over to a different grant.
            clearOperation()
        }
        .onChange(of: trigger) { _, value in
            if value == "record" { model = "" }
            else { receiver = nil; showPreview = false; supportsRemoteNotices = nil }
        }
    }

    private func cancel() {
        guard !saving, !discard else { return }
        if dirty { discard = true } else { close() }
    }

    private func clearOperation() {
        operation = ""
        input = .object([:])
        network = false
        showPreview = false
        receiver = nil
        model = ""
        trigger = "manual"
    }

    private var sourceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Name"))
                TextField("", text: $name)
                    .labelsHidden().desktopInput(.name)
                    .accessibilityLabel(L10n.text("Name"))
                    .focused($editingName)
                    .onAppear { editingName = name.isEmpty }
                    .accessibilityIdentifier("area-automation-name")
                if !name.isEmpty && !AreaRulePolicy.validName(name) {
                    Text(L10n.text("Use 1 to 80 characters after trimming spaces.")).foregroundStyle(DesktopWarning())
                }
            }
            if choices.isEmpty {
                Text(L10n.text("Enable a connector with an automation action in Components.")).foregroundStyle(DesktopSecondary())
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    let sources = choices
                    DesktopPicker(L10n.text("Source"), selection: $bindingID,
                                  options: [DesktopOption("", ccText("Choose…", "请选择…"))] + sources.map {
                                      DesktopOption($0.fieldID, ComponentConfiguration.choiceLabel($0, in: sources))
                                  })
                        .accessibilityIdentifier("area-automation-source")
                    if let binding {
                        let source = client.bindingSource(binding, workspace: workspace)
                        if !source.isEmpty && source != binding.fieldName {
                            ComponentSettingText(source, .source)
                        }
                    }
                }
            }
            if let source {
                if let templates = source.connector["automations"]?.arrayValue, !templates.isEmpty {
                    templatePicker(templates, copy: source.copy)
                }
                let title = L10n.text("Operation")
                ComponentSettingRow(title) {
                    VStack(alignment: .leading, spacing: 4) {
                        DesktopPicker(title, selection: Binding(
                            get: { operation }, set: { id in
                                guard id != operation, id.isEmpty || operations.contains(where: { $0.fieldID == id }) else { return }
                                selectOperation(id, input: .object([:]))
                            }), options: [DesktopOption("", ccText("Choose…", "请选择…"))] + operations.map(source.option),
                            showsLabel: false)
                        .accessibilityIdentifier("area-automation-operation")
                        if let details = selected?.permissionDetail, !details.isEmpty {
                            ComponentSettingText(details, .detail)
                        }
                    }
                }
            }
        } header: { DesktopSectionHeader(L10n.text("Source and action")) }
    }

    private func selectOperation(_ id: String, input initial: ComponentJSON) {
        let changed = operation != id
        operation = id
        input = ComponentConfiguration.applyingDefaults(selected?["input"] ?? .null, to: initial)
        network = false
        model = ""
        receiver = nil
        showPreview = false
        if !modes.contains(trigger) { trigger = modes[0] }
        if changed { notice = notices.first?.fieldID ?? "" }
    }

    // Applying a template replaces the draft. Keep the prompt available
    // even when a user wants to reapply the same starting values.
    private func templatePicker(_ templates: [ComponentJSON], copy: ComponentCopy) -> some View {
        let allowed = Set(operations.map(\.fieldID))
        return DesktopPicker(L10n.text("Start from a template"), selection: Binding<String?>(
            get: { nil },
            set: { id in
                guard let item = templates.first(where: { $0.fieldID == id }),
                      allowed.contains(item.text("operation")) else { return }
                use(item)
            }
        ), options: templates.map {
            DesktopOption(Optional($0.fieldID), copy.resolve($0.fieldName), disabled: !allowed.contains($0.text("operation")))
        }, showsLabel: false, allowsReselection: true)
        .accessibilityIdentifier("area-automation-template")
    }

    // Keep the actual limit visible at authorization even if the two-zone
    // preview pushes the rest of the form below the fold.
    @ViewBuilder private var runLimit: some View {
        let title = ccText("Run limit", "运行上限")
        let control = HStack(spacing: 8) {
            ComponentSettingText(ccText("\(budget)", "\(budget) 次"), .number)
                .accessibilityHidden(true)
            Stepper(L10n.text("Run limit \(budget)"), value: $budget, in: 1...100)
                .labelsHidden()
                .accessibilityIdentifier("area-automation-run-limit")
        }
        if trigger == "schedule" {
            HStack(spacing: 12) {
                ComponentSettingText(title)
                control
            }
        } else {
            ComponentSettingRow(title) { control }
        }
    }

    private var triggerSection: some View {
        Section {
            DesktopPicker(L10n.text("Trigger"), selection: $trigger,
                          options: modes.map { DesktopOption($0, L10n.lookup($0.capitalized)) })
                .accessibilityIdentifier("area-automation-trigger")
            if trigger == "record" {
                if notices.count > 1 {
                    DesktopPicker(L10n.text("Record"), selection: $notice,
                                  options: notices.map { DesktopOption($0.fieldID, source?.copy.resolve($0.fieldName) ?? $0.fieldName) })
                }
                notificationTarget
                let previewTitle = L10n.text("Include record title in notifications")
                ComponentSettingRow(previewTitle) {
                    Toggle(previewTitle, isOn: $showPreview).labelsHidden().toggleStyle(.switch)
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let selected = notices.first(where: { $0.fieldID == notice }),
                       selected["timeField"] != nil || selected["zoneField"] != nil {
                        Text(L10n.text("Each record’s time and time zone take priority. The settings below fill in missing values."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    clock
                }
            }
            if trigger == "schedule" {
                ScheduleEditorClock(workspace: workspace, device: .autoupdatingCurrent, draft: $scheduleDraft)
                DesktopPicker(L10n.text("Repeat"), selection: $weekday,
                              options: [DesktopOption(0, L10n.text("Daily"))] + weekdayNames.enumerated().map {
                                  DesktopOption($0.offset + 1, $0.element)
                              })
                if let preview = scheduleDraft.preview(weekday: weekday), let zone = scheduleDraft.zoneID {
                    SettingsDetail(ccText("First run if enabled now", "现在启用后的首次运行"),
                                   value: AutomationPresentation.timestamp(Int(preview.timeIntervalSince1970), zone: zone))
                        .monospacedDigit()
                }
            }
            if trigger != "schedule" { runLimit }
            if !refresh && trigger != "record" {
                let models = workspace.state.models.filter { $0.kind.isLocal && workspace.state.canUse($0, interactively: false) }
                DesktopPicker(L10n.text("Model"), selection: $model,
                              options: [DesktopOption("", L10n.text("None"))] + models.map {
                                  DesktopOption($0.id.uuidString, $0.localPickerName)
                              })
            }
        } header: { DesktopSectionHeader(L10n.text("Trigger and limits")) }
    }

    private var notificationTarget: some View {
        VStack(alignment: .leading, spacing: 6) {
            if supportsRemoteNotices == true {
                DesktopPicker(L10n.text("Notify on"), selection: Binding(
                    get: { receivingDevice },
                    set: { if let id = $0 { receiver = id; showPreview = false } }
                ), options: workspace.state.devices.map {
                    DesktopOption(Optional($0.id), workspace.deviceLabel($0.id), systemImage: workspace.deviceSymbol($0.id))
                }, placeholder: L10n.text("Choose device"))
                Text(L10n.text("Open Aides on the receiving Mac and allow notifications when prompted."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else if supportsRemoteNotices == false {
                SettingsDetail(L10n.text("Notify only on this device"), value: workspace.deviceLabel(workspace.deviceID))
                Text(L10n.text("Update the App Server to send notifications to another device."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else if let noticeError {
                Text(verbatim: noticeError).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { noticeAttempt += 1 }
                    .buttonStyle(.desktopFlat)
            } else {
                ProgressView(ccText("Checking notification devices…", "正在核实通知接收设备…")).controlSize(.small)
            }
        }
        .task(id: noticeAttempt) {
            let epoch = approvedScope.epoch
            supportsRemoteNotices = nil
            noticeError = nil
            do {
                let response = try await client.request("revision")
                guard approvedScope.epoch == epoch else { return }
                guard response["revision"]?.intValue != nil else { throw ServerError.invalidResponse }
                supportsRemoteNotices = response.flag("remoteNotifications")
            } catch {
                guard !Task.isCancelled, approvedScope.epoch == epoch else { return }
                noticeError = error is CancellationError ? L10n.text("Reload before saving.") : L10n.error(error.localizedDescription)
            }
        }
        .id(approvedScope.epoch)
    }

    private var clock: some View {
        SettingsField(ccText("Time", "时间") + " (" + draftClock.zone.identifier + ")") {
            DatePicker(draftClock.zone.identifier, selection: $time, displayedComponents: .hourAndMinute)
                .environment(\.timeZone, draftClock.zone)
                .monospacedDigit().labelsHidden().desktopSelectionControl()
        }
    }

    private var accessSection: some View {
        Section {
            if refresh {
                VStack(alignment: .leading, spacing: 6) {
                    if let execution = selected?["execution"] {
                        if HostCapability.isSync(execution), let binding {
                            let account = client.connections.first { $0.fieldID == binding.text("connection") }
                            let scope = BackgroundReadDisclosure.scope(binding, account: account, input: input,
                                accountName: account.map { client.accountLabel($0) })
                            Text(verbatim: scope.joined(separator:"\n"))
                                .desktopUIFont(.callout).textSelection(.enabled)
                                .onChange(of:scope) { network = false }
                        } else {
                            Text(execution.text("url")).desktopUIFont(.callout)
                            Text(binding?.text("name") ?? "").desktopUIFont(.callout)
                            let fields = BackgroundReadDisclosure.fields(execution,configuration:binding?["configuration"],input:input)
                            Text(fields.joined(separator:"\n")).desktopUIFont(.callout).textSelection(.enabled)
                        }
                    }
                    let networkTitle = L10n.text("Allow background network reads")
                    ComponentSettingRow(networkTitle) {
                        Toggle(networkTitle, isOn: $network).labelsHidden().toggleStyle(.switch)
                    }
                    .onChange(of: input) { network = false }
                }
            }
            if let area = workspace.state.areas.first(where: { $0.id == client.area }) {
                SettingsDetail(L10n.text("Area"), value: area.name)
            }
            SettingsDetail(L10n.text("Initiator"), value: workspace.deviceLabel(workspace.deviceID))
            VStack(alignment: .leading, spacing: 6) {
                SettingsDetail(L10n.text("Run on"), value: workspace.componentHostName)
                Text(L10n.text("This permission applies to background runs, independently of your chats."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } header: { DesktopSectionHeader(L10n.text("Background access")) }
    }

    private func use(_ item: ComponentJSON) {
        selectOperation(item.text("operation"), input: item["input"]?.objectValue.map(ComponentJSON.object) ?? .object([:]))
        name = source?.copy.resolve(item.fieldName) ?? item.fieldName
        let mode = item.text("trigger")
        trigger = modes.contains(mode) ? mode : modes[0]
        weekday = min(max(0, item["weekday"]?.intValue ?? 0), 7)
        let parts = item.text("schedule").split(separator: ":").compactMap { Int($0) }
        if parts.count == 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) {
            if trigger == "schedule" { scheduleDraft.setTime(item.text("schedule")) }
            else { time = draftClock.calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: Date()) ?? Date() }
        }
        if trigger == "schedule", !item.text("timeZone").isEmpty { scheduleDraft.select(item.text("timeZone")) }
        // Defaults cannot select a model, raise the limit or change the account.
        budget = 1
    }

    private func save() {
        guard canSave, let timing = draftClock.ruleFields(trigger: trigger, recordTime: time,
                                                          schedule: scheduleDraft, weekday: weekday) else { return }
        let pin = approvedScope
        let notification = trigger == "record"
        var body: ComponentClient.Payload = ["binding": .string(bindingID), "name": .string(name.trimmed),
            "trigger": .string(trigger), "operation": .string(operation), "input": input, "budget": .number(Double(budget))]
        body.merge(timing) { _, value in value }
        body["workspaceID"] = client.catalog?["workspaceID"]
        if let host = workspace.files.board.host { body["expectedHost"] = .string(host.uuidString) }
        if refresh { body["network"] = .bool(network) }
        else if trigger == "record" {
            guard let target = receivingDevice else { return }
            body["input"] = .object([:])
            body["notice"] = .string(notice)
            body["target"] = .string(target.uuidString)
            body["preview"] = .bool(showPreview)
        } else if !model.isEmpty { body["model"] = .string(model) }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try pin.check(workspace, client: client)
                if notification, receivingDevice == workspace.deviceID { await RecordNotifications.shared.authorize() }
                try pin.check(workspace, client: client)
                try await client.change("automate", body, at: pin.revision)
                guard pin.session == ChatSession(workspace) else { return }
                if notification { NotificationCenter.default.post(name: RecordNotifications.enabled, object: nil) }
                close()
            } catch {
                if pin.session == ChatSession(workspace) {
                    if trigger == "schedule", scheduleDraft.fromProfile,
                       case ServerError.response(409, _) = error { scheduleDraft.failed = true }
                    self.error = L10n.error(error.localizedDescription)
                }
            }
        }
    }
}
