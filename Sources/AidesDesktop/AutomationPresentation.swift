import AidesCore
import Foundation

/// A saved preference and the ability to execute now are separate facts.
struct AutomationPresentation {
    let rule: ComponentJSON
    let binding: ComponentJSON?
    let accountIssue: AccountAccessIssue?
    let blockage: String?
    let canRun: Bool
    let canToggle: Bool
    let status: String

    @MainActor init(_ rule: ComponentJSON, client: ComponentClient, now: Date = .now) {
        self.rule = rule
        let binding = client.bindings.first {
            $0.fieldID == rule.text("binding") && $0["version"]?.intValue != nil &&
            $0["version"] == rule["bindingVersion"] && $0.text("kind") == "connector" && $0.items("projects").isEmpty
        }
        self.binding = binding
        let issue = binding.flatMap { client.accountIssue(for: $0) }
        accountIssue = issue
        let package = binding.flatMap { source in client.installations.first { $0.fieldID == source.text("installation") } }
        let problem: String?
        if !client.areaEnabled {
            problem = L10n.text("Components are paused in this Area.")
        } else if let package, client.isPaused(package) {
            problem = ccText("Resume \(package.componentName) in this Area’s Components.",
                             "请在此领域的“组件”中恢复「\(package.componentName)」。")
        } else if let issue {
            problem = issue.reason
        } else if rule.text("status") == "revoked" {
            problem = ccText("Review access in Components, then authorize a new rule.", "请在“组件”中检查授权，再创建并授权新规则。")
        } else if let binding, let package, client.isMember(package), package.canJoinArea,
                  binding.flag("enabled"), binding.strings("operations").contains(rule.text("operation")),
                  binding["connection"]?.stringValue == nil || client.accountStatus(binding.text("connection")) == .active {
            problem = nil
        } else {
            problem = ccText("Check the source and permissions in Components.", "请在“组件”中检查来源和权限。")
        }
        blockage = problem
        let limited = !AreaRulePolicy.availableBudget(rule)
        let retry = rule["retryAfter"]?.intValue.map { Double($0) > now.timeIntervalSince1970 } ?? false
        let state = rule.text("status")
        canToggle = AreaRulePolicy.canToggle(rule, area: client.areaEnabled, issue: problem != nil)
        canRun = AreaRulePolicy.canRun(rule, area: client.areaEnabled, issue: problem != nil || retry)
        if state == "revoked" || state == "interrupted" {
            status = L10n.lookup(state.capitalized)
        } else if !rule.flag("enabled") || !AreaRulePolicy.configured(rule) {
            status = L10n.text("Paused")
        } else if problem != nil {
            status = L10n.text("Unavailable")
        } else if state == "ready", RuleDisclosure.notificationIssue(rule) != nil {
            status = ccText("Notifications need attention", "需要设置通知")
        } else if limited && !["failed", "queued", "running"].contains(state) {
            status = L10n.text("Exhausted")
        } else {
            status = Self.runStatus(state)
        }
    }

    static func runStatus(_ state: String) -> String {
        switch state {
        case "ready", "running", "failed", "paused", "queued", "completed", "revoked", "interrupted", "exhausted":
            L10n.lookup(state.capitalized)
        default: L10n.text("Unknown")
        }
    }

    var next: String? {
        guard blockage == nil, rule.flag("enabled"), AreaRulePolicy.configured(rule),
              ["ready", "failed", "completed", "running"].contains(rule.text("status")),
              AreaRulePolicy.availableBudget(rule), rule.text("trigger") == "schedule",
              let stamp = rule["nextTrigger"]?.intValue else { return nil }
        return Self.timestamp(stamp, zone: rule.text("timeZone"))
    }

    /// The scheduler supplies an instant. Show the rule's wall time first,
    /// followed by this Mac's date and time when crossing time zones.
    static func timestamp(_ seconds: Int, zone: String, local: TimeZone = .autoupdatingCurrent,
                          locale: Locale = L10n.locale) -> String {
        let date = Date(timeIntervalSince1970: Double(seconds))
        func display(_ timeZone: TimeZone) -> String {
            date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                            locale: locale, timeZone: timeZone)) + " (" + timeZone.identifier + ")"
        }
        guard let source = TimeZone(identifier: zone), source.identifier != local.identifier else { return display(local) }
        return display(source) + "\n" + ccText("This Mac: ", "这台 Mac：") + display(local)
    }
}

/// Keep the time zone shown in the editor fixed through authorization, even
/// when this Mac changes time zones with a draft open.
struct AutomationDraftClock {
    let zone: TimeZone

    var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = zone
        return value
    }

    func wallTime(_ time: Date) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// Mirrors the server's strict wall-clock schedule for preview purposes.
    /// Only a saved rule can supply the authoritative next trigger.
    func preview(_ time: Date, weekday: Int, after now: Date = .now) -> Date? {
        var match = calendar.dateComponents([.hour, .minute], from: time)
        match.weekday = (1...7).contains(weekday) ? weekday : nil
        match.second = 0
        return calendar.nextDate(after: now, matching: match, matchingPolicy: .strict, repeatedTimePolicy: .first)
    }
}
