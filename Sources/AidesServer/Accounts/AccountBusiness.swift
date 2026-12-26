import AidesCore
import Foundation

extension ServerState {
    /// Human-facing labels only. Never use a name, category, or abbreviated
    /// identifier to infer the target of an operation or a model grant.
    func connectionLabel(_ id: UUID) -> String? {
        let link = accounts.links[id]
        guard let row = components.connections[id] ?? link?.recovery?["row"], row["id"]?.uuid == id,
              row["workspace"] == nil || row["workspace"]?.uuid == workspaceID,
              let name = row["name"]?.stringValue else { return nil }
        let identity = link.flatMap { accounts.identities[$0.account] }
        var parts = [name]
        if let alias = identity?.name, alias != name { parts.insert(alias, at: 0) }
        if accounts.links.count > 1 { parts.append(String(id.uuidString.prefix(8))) }
        return parts.joined(separator: " · ")
    }

    /// Project only the reason for an inactive grant. The chat chooser and
    /// component catalog never open the vault or contact a provider.
    func credentialIssue(_ id: UUID, status: AccountConnectionStatus) -> AccountCredentialIssue? {
        if status == .reauthorizationRequired, let row = components.connections[id],
           !trustsCredential(row) { return .credentialUnavailable }
        guard status == .reauthorizationRequired,
              let expiry = components.connections[id]?["expiresAt"]?.intValue,
              Double(expiry) <= Date.now.timeIntervalSince1970 else { return nil }
        return .expired
    }

    /// A separate catalog table keeps lifecycle state out of mutable binding
    /// settings and the credential projection used by pre-Accounts clients.
    func accountAccess(_ visible: Set<UUID>) -> CJ {
        var access = [String:CJ]()
        for id in visible {
            guard let label = connectionLabel(id) else { continue }
            let status = accountState(id)
            var fields: [String:CJ] = ["label":.string(label),"status":.string(status.rawValue)]
            if let issue = credentialIssue(id, status:status) { fields["credentialIssue"] = .string(issue.rawValue) }
            if status == .active {
                fields["expiresAt"] = components.connections[id]?["expiresAt"]
                if accounts.links[id]?.recovery?["replacement"] != nil { fields["pendingRecovery"] = .bool(true) }
            }
            access[id.uuidString] = .object(fields)
        }
        return .object(access)
    }

    /// A placeholder carries no component content and cannot acquire a grant.
    /// A retired link may retain the last frozen page after the connector
    /// was disabled and bumped. Never follow a replacement connector.
    func unavailablePage(_ page: ComponentBinding, connector: ComponentBinding) -> Bool {
        guard page.enabled, page.kind == .widget || page.kind == .view, page.projects.isEmpty,
              componentsEnabled(page.area), bindingInTime(page.id), bindingInTime(connector.id),
              page.area == connector.area, page.component == connector.component, connector.projects.isEmpty,
              connector.kind == .connector, let config = components.settings[page.id],
              config["connector"]?.uuid == connector.id,
              let id = components.settings[connector.id]?["connection"]?.uuid,
              let link = accounts.links[id], let row = components.connections[id] ?? link.recovery?["row"],
              row["id"]?.uuid == id, row["entry"]?.text == connector.entry,
              row["installation"]?.text == page.component else { return false }
        if !connector.enabled, let recovery = link.recovery,
           let prior = config["connectorVersion"]?.intValue, prior < Int.max, connector.version == prior + 1,
           recovery["choices"]?.list.contains(where: {
               $0["id"]?.uuid == connector.id && $0["area"]?.uuid == page.area &&
                   $0["version"]?.intValue == prior && $0["enabled"] == .bool(true)
           }) == true {
            return accountState(id) != .active || recovery["replacement"] != nil
        }
        return connector.enabled && config["connectorVersion"]?.intValue == connector.version && accountState(id) != .active
    }

    /// Only describe a missing tool to its authenticated chooser, never as a
    /// selectable TurnOption. A stale client thus cannot approve it for a model.
    func unavailableAccountTools(in scope: ResolvedScope) -> [AccountAccessIssue] {
        guard let area = scope.areaID, componentsEnabled(area), let workspaceID else { return [] }
        let members = componentMembership[area] ?? []
        var issues = [AccountAccessIssue]()
        for binding in bindings ?? [] where binding.kind == .connector && binding.area == area &&
            (binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID })) &&
            members.contains(binding.component) && bindingInTime(binding.id) {
            guard let settings = components.settings[binding.id], let id = settings["connection"]?.uuid,
                  let label = connectionLabel(id), let package = installed?[binding.component],
                  let row = components.connections[id] ?? accounts.links[id]?.recovery?["row"],
                  row["installation"]?.text == binding.component, row["entry"]?.text == binding.entry,
                  let operations = package.definition(binding)?["operations"]?.arrayValue,
                  operations.contains(where: {
                      settings["operations"]?.strings.contains($0["id"]?.text ?? "") == true &&
                          OperationEligibility.permits($0, "agent")
                  }) else { continue }
            let status = accountState(id)
            let retired = accounts.links[id]?.recovery != nil
            guard (binding.enabled || retired), status != .active ||
                    (!binding.enabled && accounts.links[id]?.recovery?["replacement"] != nil) else { continue }
            let name = settings["name"]?.stringValue ?? package.manifest.name
            issues.append(.init(id:binding.id,workspace:workspaceID,connection:id,
                                label:name + " · " + label,status:status,credentialIssue:credentialIssue(id,status:status)))
        }
        return issues
    }
}
