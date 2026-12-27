import AidesCore
import SwiftUI

/// Mail counters are account grants. They do not authorize a connector,
/// create a refresh rule, or allow the component to inspect mail bodies.
enum MailWidgetCounter: String, CaseIterable {
    case snapshot, important, pending, today

    static let prerequisites: Set<String> = ["mail.list", "mail.sync"]
    static let optionalScopes = allCases.compactMap(\.scope)
    var scope: String? { self == .snapshot ? nil : "mail." + rawValue }

    var label: String {
        switch self {
        case .snapshot: L10n.text("Unread messages")
        case .important: ccText("Important (starred or flagged)", "重要邮件（已加星标或旗标）")
        case .pending: ccText("Pending reply (unread and starred or flagged)", "待回复（已加星标或旗标且未读）")
        case .today: ccText("Received today in the schedule’s time zone", "按计划时区统计今日收件")
        }
    }

    func allowed(by scopes: Set<String>) -> Bool {
        Self.prerequisites.isSubset(of: scopes) && (scope.map(scopes.contains) ?? true)
    }

    static func validSelection(_ scopes: [String]) -> Bool {
        let selected = Set(scopes)
        return selected.isDisjoint(with: optionalScopes) || prerequisites.isSubset(of: selected)
    }

    static func validBinding(_ operations: Set<String>) -> Bool {
        operations.contains("refresh") || !allCases.contains { operations.contains($0.rawValue) }
    }

    static func isService(_ operation: ComponentJSON, provider: String, action: String, caller: String) -> Bool {
        let execution = operation["execution"]
        return operation.text("connection") == provider && operation.strings("availability") == [caller]
            && execution?.text("adapter") == "host" && execution?["version"]?.intValue == 1
            && execution?.text("capability") == (action == "refresh" ? "sync" : "service") && execution?.text("action") == action
            && execution?["profile"]?.text("id") == provider
    }

    static func offered(by connector: ComponentJSON?, provider: String) -> [String] {
        let operations = connector?.items("operations") ?? []
        guard operations.contains(where: {
            $0.fieldID == "refresh" && isService($0, provider:provider, action:"refresh", caller:"automation")
        }) else { return [] }
        return allCases.compactMap { item in
            operations.contains(where: {
                $0.fieldID == item.rawValue && isService($0, provider:provider, action:"read", caller:"widget")
            }) ? item.scope : nil
        }
    }
}

enum MailOAuthProvider: String {
    case fastmail, outlook

    var origin: String {
        self == .fastmail ? "https://api.fastmail.com" : "https://graph.microsoft.com"
    }

    static func connector(entry: String, choices: [ComponentJSON]) -> Self? {
        guard let provider = Self(rawValue:entry), choices.count == 1,
              choices[0].fieldID == entry, choices[0].text("origin") == provider.origin else { return nil }
        return provider
    }

    func matches(_ account: ComponentJSON) -> Bool {
        account.text("entry") == rawValue && account.text("declaration") == rawValue
            && account.text("origin") == origin && account.text("method") == "oauth"
    }
}

extension ComponentAccountDraft {
    mutating func setMailScope(_ scope: String, enabled: Bool) {
        var selected = Set(scopes)
        if enabled { selected.insert(scope) } else { selected.remove(scope) }
        if !MailWidgetCounter.prerequisites.isSubset(of:selected) {
            selected.subtract(MailWidgetCounter.optionalScopes)
        }
        scopeText = selected.sorted().joined(separator:", ")
    }
}

struct MailAccountPermissions: View {
    let profile: ComponentMailProfile?
    let scopes: [String]
    @Binding var draft: ComponentAccountDraft
    var route: MailConsent? = nil

    private func needsPermission(_ scope: String) -> Bool {
        guard route != nil, !draft.scopes.contains(scope) else { return false }
        switch scope {
        case "mail.send": return !draft.scopes.contains("mail.draft")
        case "mail.sync": return !draft.scopes.contains("mail.list")
        case "mail.local","mail.cloud": return !draft.scopes.contains("mail.agent")
        default: return false
        }
    }

    private func prerequisite(_ scope: String) -> String? {
        guard needsPermission(scope) else { return nil }
        switch scope {
        case "mail.send": return ccText("Allow drafts before sending.", "发送前请先允许访问草稿。")
        case "mail.sync": return ccText("Allow message listing before background refresh.", "后台刷新需要先允许读取邮件列表。")
        case "mail.local", "mail.cloud": return ccText("Allow mail access in chat before choosing a model.", "请先允许在聊天中访问邮件，再选择模型。")
        default: return nil
        }
    }

    private func permission(_ scope: String, title: String) -> some View {
        Toggle(isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ draft.setMailScope(scope,enabled:$0) })) {
            Text(verbatim:title).fixedSize(horizontal:false,vertical:true)
        }.toggleStyle(.switch).help(scope).accessibilityIdentifier(scope)
    }

    var body: some View {
        ForEach(scopes.filter { !MailWidgetCounter.optionalScopes.contains($0) },id:\.self) { scope in
            permission(scope,title:route?.label(scope) ?? ComponentMailProfile.permissionLabel(scope,sending:profile?.sending == true))
                .disabled(needsPermission(scope))
            if let reason = prerequisite(scope), scope != "mail.cloud" || !scopes.contains("mail.local") {
                Text(reason).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
        let options = MailWidgetCounter.allCases.filter { $0.scope.map(scopes.contains) ?? false }
        if !options.isEmpty {
            let ready = MailWidgetCounter.prerequisites.isSubset(of:draft.scopes)
            Text(L10n.text("Optional inbox counts")).desktopUIFont(.headline)
            Text(L10n.text("Allow headers and background refresh first. Each count covers up to 50 recent messages. Enable a refresh schedule separately in Automations."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            ForEach(options,id:\.self) { item in
                if let scope = item.scope { permission(scope,title:item.label).disabled(!ready) }
            }
        }
    }
}
