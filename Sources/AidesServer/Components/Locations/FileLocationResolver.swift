import AidesCore
import Foundation

struct LocationOperation: Sendable {
    let page: ComponentBinding
    let presentation: CJ
    let definition: CJ
    let source: String
    let grant: String
    let automatic: Bool
}

/// Kept inside the trusted host. This also supplies the two independent
/// endpoints of an explicit copy; a ticket alone is never a transfer permit.
struct ResolvedFileLocation: Sendable {
    fileprivate(set) var location: FileLocation
    let binding: ComponentBinding
    let page: ComponentBinding
    let settings: CJ
    let resource: String
    let packageKey: String
    let areaEpoch: UUID?
    let operations: [FileLocationAction:LocationOperation]
    var item: ResolvedLocationItem?
    var provider: FileLocationProvider { location.provider }
}

extension ServerState {
    func fileLocations(workspace: UUID, area: UUID, project: UUID?, device: UUID,
                       desktops: [AppleDeviceStatus]) throws -> [ResolvedFileLocation] {
        try requirePairedDevice(device)
        try requireArea(area)
        guard workspace == workspaceID,
              project == nil || app.projects.contains(where: { $0.id == project && $0.areaID == area })
        else { throw ComponentAdapterError.denied }
        guard componentsEnabled(area) else { return [] }
        // Discovery may include an inactive account's recovery row only.
        // Live actions below always require activeBinding/pageConnector.
        func eligible(_ binding: ComponentBinding) -> Bool {
            guard binding.area == area, binding.enabled, !componentPaused(binding.component, in: area), binding.generation != nil,
                  binding.projects.isEmpty || project.map(binding.projects.contains) == true else { return false }
            if componentsAllowed(binding) { return true }
            let connector = components.settings[binding.id]?["connector"]?.uuid ?? binding.id
            guard components.areaMembers == nil || components.areaMembers?[area]?.contains(binding.component) == true,
                  let id = components.settings[connector]?["connection"]?.uuid else { return false }
            return [.paused,.reauthorizationRequired].contains(accountState(id))
        }
        let visible = (bindings ?? []).filter(eligible)
        let views = visible.filter { $0.kind == .view && bindingInTime($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        var results = [ResolvedFileLocation]()
        for binding in visible where binding.kind == .connector {
            try Task.checkCancellation()
            guard let package = installed?[binding.component], package.storageKey == binding.component,
                  package.generation != nil, let definition = package.definition(binding),
                  let settings = components.settings[binding.id], let resources = settings["resources"]?.strings else { continue }
            let pages = views.filter {
                $0.component == binding.component && components.settings[$0.id]?["connector"]?.uuid == binding.id &&
                    components.settings[$0.id]?["connectorVersion"]?.intValue == binding.version
            }
            guard !pages.isEmpty else { continue }
            let scope = LocationScope(state: self, workspace: workspace, project: project, package: package,
                                      binding: binding, settings: settings, definition: definition, pages: pages)
            if let grants = try? HostFileSelection.grants(settings), let grant = grants["source"] ?? grants["output"], grant.metric == nil,
               grant.installation == binding.component, grant.entry == binding.entry, grant.area == area,
               grant.binding == binding.id, grant.target == devices?.host, grant.target != nil, resources.contains(grant.resource),
               grant.pin.name != nil || grant.actions.contains("list") || (grants["source"] == nil && grant.actions == ["create"]) {
                let root = grant.pin.name ?? grant.pin.root.lastPathComponent
                var actions: Set<FileLocationAction> = [.browse]
                if grant.actions.contains("read") {
                    actions.formUnion([.select, .preview])
                    if grant.actions.contains("transfer") { actions.insert(.read) }
                }
                var outputRoot: String?
                if let target = grants["output"], target.resource == grant.resource, target.actions == ["create"],
                   target.target == grant.target, target.binding == binding.id, target.installation == binding.component,
                   target.entry == binding.entry, target.pin.name == nil, target.area == area {
                    actions.insert(.create)
                    outputRoot = target.pin.root.lastPathComponent
                }
                if let location = try? scope.resolve(.host, root:root, resource:grant.resource, device:grant.target,
                                                     allowed:actions, outputRoot:outputRoot) { results.append(location) }
            }
            if let apple = settings["apple"], apple["profile"] == .string("apple.files"),
               resources.contains("apple"), let target = apple["device"]?.uuid, apple["grant"]?.uuid != nil,
               apple["revision"]?.intValue == binding.version, apple["resource"]?.stringValue?.isEmpty == false,
               let root = apple["label"]?.stringValue, (try? requirePairedDevice(target)) != nil {
                let device = desktops.first { $0.device == target }?.capabilities
                let service = device?.services.first { $0.profile == "apple.files" }
                let status: FileLocationStatus
                if device == nil { status = .offline }
                else if device?.session == .locked { status = .locked }
                else if device?.session != .interactive { status = .unavailable }
                else {
                    switch service?.access {
                    case .limited, .authorized:
                        status = service?.operations.contains("browse") == true ? .available : .unavailable
                    case .denied, .restricted, .notDetermined, .writeOnly: status = .denied
                    case .unknown, .unavailable, nil: status = .unavailable
                    }
                }
                var enabled = Set(apple["actions"]?.strings ?? [])
                if status == .available { enabled.formIntersection(service?.operations ?? []) }
                let actions = Set(enabled.compactMap(FileLocationAction.init(rawValue:)))
                if let location = try? scope.resolve(.apple, root:root, resource:"apple", device:target,
                                                     allowed:actions, status:status) { results.append(location) }
            }
            guard resources.count == 1, let resource = resources.first, let key = settings["connection"]?.uuid,
                  let row = components.connections[key], let account = try? HostAccount.decode(row),
                  account.id == key, account.workspace == workspace, account.installation == package.installation,
                  account.entry == binding.entry, let provider = FileLocationProvider(rawValue: account.declaration),
                  [.onedrive,.webdav,.googledrive,.dropbox].contains(provider) else { continue }
            if provider == .dropbox {
                guard binding.entry == "dropbox", !binding.eligible,
                      (try? DropboxRoot(resource,subject:account.subject)) != nil else { continue }
            }
            if provider == .onedrive {
                let parts = resource.components(separatedBy:"/")
                guard parts.count == 2, parts.allSatisfy(OneDrive.validID), parts[1].lowercased() != "root" else { continue }
            }
            if provider == .googledrive && !GoogleDriveItem.valid(resource) { continue }
            if provider == .webdav && resource != "dav" { continue }
            let status: FileLocationStatus
            switch accountState(key) {
            case .active:
                if account.expired { status = .expired }
                else if provider == .googledrive, (try? GoogleDriveService.requireView(account)) == nil { status = .unavailable }
                else { status = .available }
            case .paused: status = .paused
            case .reauthorizationRequired: status = .expired
            case .disconnected: continue
            }
            let shortID = String(binding.id.uuidString.prefix(8))
            let root: String
            if provider == .webdav, let endpoint = account.endpoint, let url = URL(string:endpoint),
               !url.lastPathComponent.isEmpty && url.lastPathComponent != "/" {
                root = LocationScope.label(url.lastPathComponent, fallback:"•••")
            } else if [.onedrive,.googledrive,.dropbox].contains(provider), let folder = resource.split(separator:"/").last {
                root = "…" + String(folder.suffix(6))
            } else { root = shortID }
            if let location = try? scope.resolve(provider, root: root, resource: resource, account: account, status:status) {
                results.append(location)
            }
        }
        return Self.distinguishLocations(results)
    }

    // Only compare labels on the requesting device's authorized list. A
    // similarly named connection in another Area must have no effect here.
    private static func distinguishLocations(_ rows: [ResolvedFileLocation]) -> [ResolvedFileLocation] {
        struct Label: Hashable {
            let provider: FileLocationProvider
            let text: String
        }
        var accounts: [Label: Set<UUID>] = [:]
        var folders: [Label: Set<UUID>] = [:]
        for row in rows {
            guard let account = row.location.account, let connection = row.settings["connection"]?.uuid else { continue }
            accounts[Label(provider: row.provider, text: account.lowercased()), default: []].insert(connection)
            folders[Label(provider: row.provider, text: row.location.root.lowercased()), default: []].insert(row.binding.id)
        }
        func title(_ name: String, provider: FileLocationProvider, id: UUID, labels: [Label: Set<UUID>]) -> String {
            guard let matches = labels[Label(provider: provider, text: name.lowercased())], matches.count > 1 else { return name }
            let prefix = String(id.uuidString.prefix(8))
            let collisions = matches.filter { $0.uuidString.hasPrefix(prefix) }
            let rank = collisions.filter { $0.uuidString < id.uuidString }.count + 1
            let code = collisions.count > 1 ? prefix + "-" + String(rank) : prefix
            return name + " [" + code + "]"
        }
        return rows.map { row in
            let item = row.location
            guard let account = item.account, let connection = row.settings["connection"]?.uuid else { return row }
            var updated = row
            updated.location = FileLocation(reference: item.reference, provider: item.provider, name: item.name,
                account: title(account, provider: row.provider, id: connection, labels: accounts), device: item.device,
                root: title(item.root, provider: row.provider, id: row.binding.id, labels: folders), status: item.status,
                actions: item.actions, outputRoot: item.outputRoot)
            return updated
        }
    }
}

private struct LocationScope {
    let state: ServerState
    let workspace: UUID
    let project: UUID?
    let package: InstalledComponent
    let binding: ComponentBinding
    let settings: CJ
    let definition: CJ
    let pages: [ComponentBinding]

    static func label(_ value: String, fallback: String) -> String {
        guard (1...256).contains(value.utf8.count), value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.contains("/"), !value.contains("\\"), !value.contains("://"),
              !value.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return fallback }
        if value.contains("@") { return String(value.prefix(1)) + "•••" }
        return value
    }

    /// Page authorization and connector capabilities are intersected per action.
    /// Some services declare browse and transfer on separate pages.
    func resolve(_ provider: FileLocationProvider, root: String, resource: String, device: UUID? = nil,
                 account: HostAccount? = nil, allowed: Set<FileLocationAction> = Set(FileLocationAction.allCases),
                 status initial: FileLocationStatus = .available, outputRoot:String? = nil) throws -> ResolvedFileLocation {
        var status: FileLocationStatus = state.bindingInTime(binding.id) ? initial : .expired
        if let connection = settings["connection"]?.uuid, provider == .host {
            switch state.accountState(connection) {
            case .active:
                if binding.entry == "googledrive" {
                    guard let row = state.components.connections[connection] else { throw ComponentAdapterError.denied }
                    let account = try HostAccount.decode(row)
                    if (try? GoogleDriveService.requireView(account)) == nil { status = .unavailable }
                }
            case .paused: status = .paused
            case .reauthorizationRequired: status = .expired
            case .disconnected: throw ComponentAdapterError.denied
            }
        }
        let live = status == .available
        var operations = [FileLocationAction:LocationOperation]()
        let permitted = Set(settings["operations"]?.strings ?? [])
        for page in pages {
            guard let body = package.definition(page),
                  !live || (try? state.pageConnector(state.activeBinding(page.id)))?.id == binding.id else { continue }
            for op in definition["operations"]?.list ?? [] {
                guard let name = op["id"]?.stringValue, permitted.contains(name), OperationEligibility.permits(op, "view"),
                      let execution = op["execution"], execution["adapter"] == .string("host"),
                      let action = try action(for:op, execution:execution, name:name, provider:provider, account:account, live:live),
                      allowed.contains(action), operations[action] == nil else { continue }
                if provider == .apple && live {
                    _ = try AppleHost.selection(op,caller:"view",binding:binding,settings:settings,state:state,target:device)
                }
                let source = body["dataSources"]?.list.first { $0["operation"] == .string(name) }
                let manual = body["actions"]?.list.first { $0["operation"] == .string(name) }
                let automatic = (action == .browse || action == .details && manual == nil) && source != nil
                guard let id = (automatic ? source : manual)?["id"]?.stringValue else { continue }
                operations[action] = LocationOperation(page:page, presentation:body["presentationVersion"] ?? .int(NativePresentation.version),
                                                       definition:op, source:id, grant:live ? try state.pageGrant(page,binding) : "", automatic:automatic)
            }
        }
        guard let page = operations[.browse]?.page else { throw ComponentAdapterError.denied }
        let grants = try Set(operations.values.map(\.page.id)).sorted { $0.uuidString < $1.uuidString }.map { id in
            guard let page = pages.first(where:{ $0.id == id }) else { throw ComponentAdapterError.denied }
            return live ? try state.pageGrant(page, binding) : page.id.uuidString + status.rawValue
        }
        let epoch = account.flatMap { state.accounts.links[$0.id]?.generation.uuidString } ?? ""
        let revision = try TaskBasis.fingerprint(grants + [provider.rawValue, resource, epoch, project?.uuidString ?? ""])
        let reference = FileLocationReference(workspace:workspace, area:binding.area, project:project, page:page.id,
                                              binding:binding.id, revision:revision)
        var actions = Set(operations.keys)
        if provider == .host && allowed.contains(.select) { actions.insert(.select) }
        if provider == .webdav && actions.contains(.move) { actions.insert(.rename) }
        let label = account.map { account -> String in
            let alias = state.accounts.links[account.id].flatMap { state.accounts.identities[$0.account]?.name }
            let name = Self.label(account.name, fallback:"•••")
            guard let alias else { return name }
            let display = Self.label(alias, fallback:"•••")
            return display == name ? name : display + " (" + name + ")"
        }
        let location = FileLocation(reference:reference, provider:provider, name:Self.label(package.manifest.name, fallback:provider.rawValue),
                                    account:label, device:device, root:Self.label(root, fallback:String(binding.id.uuidString.prefix(8))),
                                    status:status, actions:live ? actions : [],
                                    outputRoot:live && actions.contains(.create) ? outputRoot.map { Self.label($0,fallback:"•••") } : nil)
        return ResolvedFileLocation(location:location, binding:binding, page:page, settings:settings,
                                    resource:resource,
                                    packageKey:(package.generation?.uuidString ?? "") + "/" + package.manifest.version + "/" + (package.digest ?? ""),
                                    areaEpoch:state.componentEpoch(binding), operations:live ? operations : [:])
    }

    private func action(for op:CJ, execution:CJ, name:String, provider:FileLocationProvider,
                        account:HostAccount?, live:Bool) throws -> FileLocationAction? {
        let capability = execution["capability"]?.stringValue
        let profile = execution["profile"]?["id"]?.stringValue
        switch provider {
        case .host:
            guard capability == "file", profile == nil || profile == execution["action"]?.stringValue else { return nil }
            switch execution["action"]?.stringValue {
            case "list": return .browse
            case "preview": return .preview
            case "read" where op["input"]?["properties"]?["transfer"] != nil: return .read
            case "create": return .create
            default: return nil
            }
        case .apple:
            guard capability == "apple", profile == "apple.files" else { return nil }
            return FileLocationAction(rawValue:name)
        case .onedrive, .webdav, .googledrive, .dropbox:
            guard let account, capability == "service", profile == provider.rawValue,
                  op["connection"] == .string(account.declaration),
                  let route = ServiceHost.adapters.lazy.flatMap({ $0.routes }).first(where:{
                      $0.profile == provider.rawValue && $0.operation == name && $0.callers.contains("view")
                  }), route.origin == account.origin, route.methods.contains(account.method),
                  route.scopes.isSubset(of:account.scopes) else { return nil }
            if live, let row = state.components.connections[account.id] {
                try state.checkConnection(row,id:account.id,operation:op,definition:definition)
            }
            switch name {
            case "download": return .read
            case "upload": return .create
            case "inspect": return .details
            case "previewfile": return .preview
            case "browse","details","versions","mkdir","rename","move","preview","read","create":
                return FileLocationAction(rawValue:name)
            default: return nil
            }
        }
    }
}
