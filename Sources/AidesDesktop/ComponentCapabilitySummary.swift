import AidesCore
import Foundation

/// A shared explanation never shares a permission or a source selector.
struct ComponentCapabilityGroup: Identifiable {
    let id: String
    fileprivate(set) var rows: [ComponentJSON] = []
    fileprivate var connections = Set<String>()
    fileprivate var sources = Set<String>()

    var canConnect: Bool { !connections.isEmpty }
    var canChooseSource: Bool { !sources.isEmpty }
    func canConnect(_ row: ComponentJSON) -> Bool { connections.contains(row.activationKey) }
    func canChooseSource(_ row: ComponentJSON) -> Bool { sources.contains(row.activationKey) }
    var serviceBlocked: Bool { ["approval", "serviceUnavailable", "serviceUnknown"].contains(id) }

    var title: String {
        switch id {
        case "approval": ComponentCapabilityServices.Access.approval.limit ?? ""
        case "serviceUnavailable": ComponentCapabilityServices.Access.unavailable.limit ?? ""
        case "serviceUnknown": ComponentCapabilityServices.Access.unknown.limit ?? ""
        case "connect": ccText("Connect an account", "需要连接账户")
        case "tokenOnly": ccText("Connect with a token", "使用令牌连接")
        case "chooseAccount": ccText("Choose a connected account", "选择已连接的账户")
        case "pendingApproval": ccText("Waiting for your approval", "等待你审批")
        case "review": L10n.text("Review required")
        case "accountReview": ccText("Check the existing account’s access", "核对原账户的授权")
        case "dependency": ccText("Paused until the required feature is enabled", "所需功能未启用，已暂停")
        case "partial": ccText("Some actions are unavailable", "部分操作暂不可用")
        case "unknown": ccText("Could not verify this feature. Reload to check again.", "无法核实功能状态，请重新载入。")
        case "componentPaused": ccText("Paused in this Area", "已在此领域暂停")
        case "areaPaused": ccText("Components are paused in this Area.", "此领域已暂停使用组件。")
        default: ComponentActivationCopy.reason(id)
        }
    }
}

/// Project the host preview together with the actual grants. A ready preview
/// by itself is a proposed change, never proof that a feature is usable now.
struct ComponentCapabilitySummary {
    private(set) var active = [ComponentJSON]()
    private(set) var ready = [ComponentJSON]()
    private(set) var off = [ComponentJSON]()
    private(set) var groups = [ComponentCapabilityGroup]()
    private var causes = [String: String]()
    private var optionCauses = [String: [String: String]]()

    func group(for row: ComponentJSON) -> ComponentCapabilityGroup? {
        guard let reason = causes[row.activationKey] else { return nil }
        return groups.first { $0.id == reason }
    }

    func group(for row: ComponentJSON, option: ComponentJSON) -> ComponentCapabilityGroup? {
        if let cause = optionCauses[row.activationKey]?[option.fieldID] {
            return groups.first { $0.id == cause } ?? ComponentCapabilityGroup(id: cause, rows: [row])
        }
        guard option.flag("selected") else { return nil }
        if option.flag("available"), row.text("status") == "ready", active.contains(row) || ready.contains(row) {
            return nil
        }
        return group(for: row)
    }

    @MainActor
    init(rows: [ComponentJSON], item: ComponentJSON, client: ComponentClient,
         services: ComponentCapabilityServices, pending: [ComponentJSON]?) {
        let current = item.canJoinArea && client.installations.contains(item) && client.project == nil && client.area != nil
        let member = current && client.isMember(item)
        let bindings = client.bindings.filter { $0["installation"] == item["id"] && $0.items("projects").isEmpty }
        var connectors = Set<String>()
        var selectors = Set<String>()

        for row in rows {
            let key = row.activationKey
            let reason = row.text("reason")
            let entry = row.text("entry")
            guard current else { causes[key] = "unknown"; continue }
            guard client.areaEnabled else { causes[key] = "areaPaused"; continue }
            guard !client.isPaused(item) else { causes[key] = "componentPaused"; continue }
            let binding = bindings.first { $0["id"] == row["binding"] && $0["version"] == row["version"] &&
                $0.activationKey == key }
            if row["binding"] != nil && binding == nil { causes[key] = "unknown"; continue }
            if row.text("status") == "ready" {
                if !row.flag("unchanged") { ready.append(row) }
                else {
                    guard member, let binding, binding.flag("enabled") else { causes[key] = "unknown"; continue }
                    switch CenterAreaStatus.bindingStatus(binding, package: item, client: client, pending: pending) {
                    case .available: active.append(row)
                    case .pending: causes[key] = "pendingApproval"; continue
                    case .review: causes[key] = "review"; continue
                    case .account: causes[key] = "accountReview"; continue
                    default: causes[key] = "unknown"; continue
                    }
                }
            }

            let isConnector = row.text("kind") == "connector"
            let actions = isConnector ? ComponentSourceActions(item: item, entry: entry, client: client,
                                                               canConnect: services.canConnect(entry: entry)) : nil
            let service = isConnector ? ServiceResourceSelection(connector: item["connectors"]?[entry], entry: entry,
                                                                 installation: item.fieldID) : nil
            let accounts = actions?.connections.filter {
                client.accountStatus($0.fieldID) == .active && $0["id"] != binding?["connection"] &&
                    (service?.accepts($0) ?? true)
            } ?? []
            let canPick = isConnector && member && binding?.flag("eligible") != true &&
                (binding == nil || binding?.flag("enabled") == true || row.flag("restoring"))
            func resolve(_ hostReason: String, operation: String? = nil) -> String {
                guard hostReason == "account", isConnector else { return hostReason }
                if canPick, accounts.contains(where: { account in
                    guard let operation, account["serviceOperations"] != nil else { return true }
                    return account.strings("serviceOperations").contains(operation)
                }) { return "chooseAccount" }
                if actions?.needsVerification == true { return "serviceUnknown" }
                if actions?.connections.isEmpty == false { return "accountReview" }
                switch services.access(entry: entry) {
                case .approval: return "approval"
                case .unknown: return "serviceUnknown"
                case .unavailable: return "serviceUnavailable"
                case .connect: return "connect"
                case .tokenOnly: return "tokenOnly"
                }
            }

            // The host only checks selected operations. For a switched-off
            // action, a blocked sign-in concerns just the explicit account
            // dependency. Local actions on the same source remain editable.
            if isConnector, actions?.connections.isEmpty == true, !services.canConnect(entry: entry),
               let connector = item["connectors"]?[entry], !connector.items("connections").isEmpty {
                let requiresAccount = Set(connector.items("operations").filter {
                    $0["connection"]?.stringValue != nil
                }.map(\.fieldID))
                for option in row.items("options") where !option.flag("selected") && requiresAccount.contains(option.fieldID) {
                    optionCauses[key, default: [:]][option.fieldID] = resolve("account", operation: option.fieldID)
                }
            }
            if row.text("status") == "disabled" {
                off.append(row)
                if !["disabled", "removed"].contains(reason) { causes[key] = reason }
                continue
            }
            var reasons = [String]()
            if !reason.isEmpty, reason != "account" { reasons.append(resolve(reason)) }
            for option in row.items("options") {
                let issue = option.text("reason")
                guard !issue.isEmpty, issue == "definitionChanged" || option.flag("selected") else { continue }
                let why = resolve(issue, operation: option.fieldID)
                optionCauses[key, default: [:]][option.fieldID] = why
                if !reasons.contains(why) { reasons.append(why) }
            }
            if reason == "account", reasons.isEmpty { reasons.append(resolve(reason)) }
            if reasons.isEmpty {
                if !row.strings("limited").isEmpty { reasons.append("partial") }
                else if row.text("status") != "ready" || !row.strings("pendingOperations").isEmpty {
                    reasons.append("unknown")
                }
            }
            // Show a real next step for a mixed connector, never a source
            // picker just because a different connector has an account.
            let accountStep = reasons.first { ["connect", "tokenOnly"].contains($0) }
            let sourceStep = reasons.first {
                ["chooseAccount", "device", "resource", "directory", "file", "authorization"].contains($0)
            }
            if member && actions?.connect == true && accountStep != nil { connectors.insert(key) }
            if canPick && sourceStep != nil { selectors.insert(key) }
            // A mixed source must not put functioning actions under a heading
            // implying that the entire service is blocked.
            if row.text("status") == "ready", !reasons.isEmpty, accountStep == nil, sourceStep == nil,
               row.items("options").contains(where: { $0.flag("available") }) {
                causes[key] = "partial"
            } else {
                causes[key] = accountStep ?? sourceStep ?? reasons.first
            }
        }

        // A page can be listed before its connector. Inherit a common reason
        // only across explicit host dependency edges, never by matching names.
        for _ in 0..<rows.count {
            var changed = false
            for row in rows where causes[row.activationKey] == "dependency" {
                let links = row.strings("dependencies")
                guard let first = links.first, let shared = causes[first], shared != "dependency",
                      links.allSatisfy({ causes[$0] == shared }) else { continue }
                causes[row.activationKey] = shared
                changed = true
            }
            if !changed { break }
        }
        for row in rows {
            let key = row.activationKey
            guard let cause = causes[key] else { continue }
            if !groups.contains(where: { $0.id == cause }) { groups.append(.init(id: cause)) }
            guard let index = groups.firstIndex(where: { $0.id == cause }) else { continue }
            groups[index].rows.append(row)
            if connectors.contains(key) { groups[index].connections.insert(key) }
            if selectors.contains(key) { groups[index].sources.insert(key) }
        }
    }
}
