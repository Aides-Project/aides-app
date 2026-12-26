import AidesCore
import Foundation

extension OperationGateway {
    func accountDirectory(_ request: CJ, state: ServerState, scope: OperationScope,
                          service: AidesService) async throws -> CJ {
        try request.fields("action revision workspaceID hostCapabilities","accounts")
        guard request["workspaceID"]?.uuid == scope.workspace,
              request["revision"] == nil || request["revision"]?.intValue == (state.contextRevision ?? 0)
        else { throw ComponentAdapterError.conflict }
        let providers = await OAuthCoordinator.current.directoryProfiles(state)
        return try await service.store.inspect { current,_ in
            guard let device = scope.device, try policy.page(device,in:current) == scope, state.contextRevision == current.contextRevision,
                  state.components.connections == current.components.connections else {
                throw ComponentAdapterError.conflict
            }
            // No outbound validation or refresh on opening the management page.
            return try current.accountDirectory(scope:scope,host:service.host,providers:providers)
        }
    }
}

extension OAuthCoordinator {
    fileprivate func directoryProfiles(_ state: ServerState) -> [UUID:OAuthProvider] {
        var result = [UUID:OAuthProvider]()
        for (id,row) in state.components.connections where row["method"] == .string("oauth") {
            guard state.accountState(id) == .active, let grant = try? HostAccount.decode(row) else { continue }
            result[id] = profile(for:grant,in:state)
        }
        return result
    }
}

extension ServerState {
    fileprivate func accountDirectory(scope: OperationScope, host: Host, providers: [UUID:OAuthProvider]) throws -> CJ {
        guard let device = scope.device else { throw ComponentAdapterError.denied }
        var byConnection = [UUID:[AccountBindingSummary]]()
        let automation = Dictionary(grouping:components.rules.filter { $0.value["binding"]?.uuid != nil }) {
            $0.value["binding"]?.uuid
        }
        var sources = [CJ]()
        for binding in bindings ?? [] where binding.kind == .connector {
            guard let settings = components.settings[binding.id] else { continue }
            if let apple = settings["apple"], let device = apple["device"]?.uuid,
               let label = apple["label"]?.stringValue, let profile = apple["profile"]?.stringValue,
               let actions = apple["actions"]?.strings {
                // System account custody stays on the selected device. Grant,
                // root and resource IDs never leave the workspace in this API.
                sources.append(.object(["id":.id(binding.id),"device":.id(device),"label":.string(label),
                    "profile":.string(profile),"actions":.array(actions.map(CJ.string))]))
            }
            guard let connection = settings["connection"]?.uuid, let link = accounts.links[connection],
                  let row = components.connections[connection] ?? link.recovery?["row"],
                  row["installation"]?.text == binding.component, row["entry"]?.text == binding.entry
            else { continue }
            let rules = (automation[binding.id] ?? []).sorted { $0.key.uuidString < $1.key.uuidString }
            let area = app.areas.first { $0.id == binding.area }
            let connector = installed?[binding.component]?.manifest.connectors?.first { $0.id == binding.entry }
            byConnection[connection,default:[]].append(AccountBindingSummary(
                id:binding.id,area:binding.area,areaName:area?.name ?? "",enabled:binding.enabled,
                rules:rules.map(\.key),name:settings["name"]?.stringValue ?? connector?.name ?? binding.entry,
                operations:settings["operations"]?.strings ?? [],ruleNames:rules.map { $0.value["name"]?.text ?? "" }))
        }
        var grouped = [UUID:[AccountConnectionSummary]]()
        for (id,link) in accounts.links {
            guard let row = components.connections[id] ?? link.recovery?["row"], row["id"]?.uuid == id,
                  let installation = row["installation"]?.uuid, let entry = row["entry"]?.stringValue,
                  let identity = accounts.identities[link.account] else { throw ComponentAdapterError.denied }
            let method = row["method"]?.text ?? "apiKey"
            var status = accountState(id)
            var issue = credentialIssue(id, status:status)
            if status == .active {
                let local = try accountStatus(id,host:host,device:device,provider:providers[id])
                if local["status"] != .string("connected") {
                    status = .reauthorizationRequired
                    if local["status"] == .string("expired") {
                        issue = .expired
                    } else if method == "oauth", providers[id] == nil {
                        issue = .notConfigured
                    } else {
                        issue = .credentialUnavailable
                    }
                }
            }
            let trusted = trustsCredential(row)
            // Legacy desktop labels refer only to an actual paired device.
            let owner = row["owner"]?.uuid.flatMap { owner in
                app.devices.contains(where:{ $0.id == owner }) ? owner : nil
            }
            let summary = AccountConnectionSummary(
                id:id,installation:installation,component:installed?[installation.uuidString]?.manifest.name ?? entry,
                entry:entry,declaration:row["declaration"]?.text ?? entry,method:method,name:row["name"]?.text ?? entry,
                scopes:row["permissions"]?.strings ?? [],owner:owner,
                paused:link.paused,status:status,bindings:byConnection[id] ?? [],
                canReauthorize:trusted && method == "oauth" && identity.proof != nil,
                pendingRecovery:link.recovery?["replacement"] != nil && status == .active,credentialIssue:issue,
                custodyUnavailable:trusted ? nil : true)
            grouped[link.account,default:[]].append(summary)
        }
        let summaries = accounts.identities.values.sorted { $0.id.uuidString < $1.id.uuidString }.map { identity in
            let connections = (grouped[identity.id] ?? []).sorted { $0.id.uuidString < $1.id.uuidString }
            // A .invalid placeholder is a routing marker. Do not expose the
            // actual tenant host or path in the directory to replace it.
            var provider = identity.provider
            if let first = connections.first, let source = ComponentServiceSource.source(first.entry),
               source.bound, source.origin == "https://" + provider {
                provider = first.component
            }
            return WorkspaceAccountSummary(id:identity.id,provider:provider,name:identity.name,paused:identity.paused,
                category:identity.category,expectedExpiry:identity.expectedExpiry,reminderEnabled:identity.reminderEnabled,
                connections:connections)
        }
        let response = WorkspaceAccountDirectory(workspaceID:scope.workspace,revision:contextRevision ?? 0,accounts:summaries)
        var fields = try CJ.encoding(response).objectValue ?? [:]
        fields["appleSources"] = .array(sources)
        return .object(fields)
    }
}
