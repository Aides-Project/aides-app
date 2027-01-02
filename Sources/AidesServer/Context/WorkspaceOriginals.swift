import AidesCore
import Foundation

/// Read-only, current-level listings. Neither a path nor a query from another
/// area is passed to a resource provider. Selected files are re-enumerated
/// under the original grant on each preview, including after recovery.
struct WorkspaceOriginals: FileLocationServing {
    let host: Host
    let store: StateStore<ServerState>
    private let access: WorkspaceReadAccess

    private init(_ access: WorkspaceReadAccess) throws {
        guard let host = access.host, let store = access.store, host.directory == access.gateway.registry.workspace,
              access.local else { throw ComponentAdapterError.denied }
        self.host = host
        self.store = store
        self.access = access
    }

    private struct Root: Hashable {
        let area: UUID
        let project: UUID?
    }

    /// Follow only a listing's own forward offsets, within the existing
    /// operation schema and file-location protocol. Neither a query nor a
    /// ticket can choose another directory or supply the next offset.
    struct Listing {
        private let maximumOffset: Int
        private var legacyPages: Int?
        private(set) var offset = 0

        init(_ request: ContextRequest?, schema: CJ?) {
            let field = schema?["properties"]?["offset"]
            let supportsPaging = field != nil || schema?["additionalProperties"] == .bool(true)
            maximumOffset = supportsPaging ? min(10_000, field?["maximum"]?.intValue ?? 10_000) : 0
            // Stored legacy lookups (including the retired named-file
            // locator) keep their original four-page scope.
            if let request, request.basis?.selectionPolicy != AppState.currentInputPolicy ||
                request.basis?.workspaceRead?.fileLocation != nil {
                legacyPages = 4
            }
        }

        mutating func advance(_ output: CJ) -> Bool {
            guard output["more"] == .bool(true), let next = output["offset"]?.intValue,
                  next > offset, next <= maximumOffset else { return false }
            if let remaining = legacyPages {
                guard remaining > 1 else { return false }
                legacyPages = remaining - 1
            }
            offset = next
            return true
        }
    }

    static func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates {
        var results = WorkspaceCandidates()
        var roots = Set<Root>()
        for page in access.state.bindings ?? [] where page.kind == .view && page.enabled &&
            access.includes(.file, area: page.area) {
            if let file = access.request?.basis?.workspaceRead?.fileLocation, page.id != file.page { continue }
            guard let id = access.state.components.settings[page.id]?["connector"]?.uuid,
                  let settings = access.state.components.settings[id],
                  settings["fileGrants"]?["source"] != nil ||
                    settings["apple"]?["profile"] == .string("apple.files") else { continue }
            if page.projects.isEmpty { roots.insert(Root(area: page.area, project: nil)) }
            for project in page.projects { roots.insert(Root(area: page.area, project: project)) }
        }
        guard !roots.isEmpty else { return results }
        guard access.local else {
            results.issues.append(.init(kind: .file, reason: .unauthorized, area: access.area))
            return results
        }
        let reader = try Self(access)
        let desktops = await AppleBroker.shared.devices(in: reader.store)
        for root in roots {
            try Task.checkCancellation()
            let available = try access.state.fileLocations(workspace: access.scope.workspaceID, area: root.area,
                project: root.project, device: access.device, desktops: desktops)
            for location in available where [.host, .apple].contains(location.provider) &&
                (root.project == nil || !location.page.projects.isEmpty) {
                if let file = access.request?.basis?.workspaceRead?.fileLocation,
                   location.page.id != file.page || location.provider != .host { continue }
                let status = location.location.status
                guard status == .available else {
                    results.issues.append(.init(kind: .file, reason: status == .offline ? .offline : .unauthorized,
                                                area: root.area))
                    continue
                }
                do {
                    let page = try await reader.list(location, query: query, selected: nil)
                    results.hits += page.hits
                    results.issues += page.issues
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let denied = (error as? ComponentAdapterError) == .denied
                    results.issues.append(.init(kind: .file, reason: denied ? .unauthorized : .unavailable,
                                                area: root.area))
                }
            }
        }
        return results
    }

    static func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String {
        let grant = try WorkspaceFileGrant.resolve(source, in: access.state)
        let reader = try Self(access)
        let desktops = await AppleBroker.shared.devices(in: reader.store)
        let roots = try access.state.fileLocations(workspace: source.workspace, area: grant.binding.area,
            project: source.project, device: access.device, desktops: desktops)
        guard let root = roots.first(where: { $0.binding.id == source.binding && $0.page.id == grant.page.id &&
            $0.provider == grant.provider && $0.location.status == .available }) else { throw ComponentAdapterError.denied }
        let results = try await reader.list(root, query: nil, selected: source.unsigned)
        guard let match = results.hits.first, results.hits.count == 1 else { throw ComponentAdapterError.conflict }
        return match.excerpt
    }

    /// Do not invoke the page as the user for an Agent. The only accepted
    /// operation here is the host's own local, read-only file list. It never
    /// dispatches a script, a service or a generic cross-area operation.
    private func agentPage(_ root: ResolvedFileLocation, grant: WorkspaceFileGrant, input: CJ,
                           request: ContextRequest) async throws -> CJ {
        let state = await store.snapshot()
        guard let frozen = access.frozen, grant.permitsAgent(frozen: frozen, in: state),
              request.deviceID == access.device, request.basis?.target.provider.isLocal == true,
              let operation = root.operations[.browse]?.definition,
              operation == (try grant.agentListing(in: state)), let execution = operation["execution"],
              let package = state.installed?[root.binding.component],
              let entry = package.manifest.connectors?.first(where: { $0.id == root.binding.entry })
        else { throw ComponentAdapterError.denied }
        let invocation = ComponentInvocation(device: access.device, source: .agent(request), binding: root.binding,
            payload: .object(["input": input]), settings: root.settings, id: UUID(), store: store,
            gateway: access.gateway, host: host, areaEpoch: root.areaEpoch)
        let stamp = try invocation.hostGrant(operation, in: state)
        _ = try ComponentRead.entry(package, path: "component.json", registry: access.gateway.registry)
        _ = try ComponentRead.entry(package, path: entry.entry, registry: access.gateway.registry)
        let read = HostRequest(input: input, operation: operation, execution: execution, settings: root.settings,
            action: "list", capability: "file", caller: "agent", profile: execution["profile"]?["id"]?.stringValue,
            binding: root.binding, device: access.device, id: invocation.id, target: grant.target, directory: nil,
            host: host, store: store, selector: root.resource, localModel: true, conditional: nil, check: {
                let live = await store.snapshot()
                _ = try access.gateway.policy.scope(for: request, in: live)
                try root.check(in: live, device: access.device)
                guard try invocation.hostGrant(operation, in: live) == stamp,
                      grant.permitsAgent(frozen: frozen, in: live) else { throw ComponentAdapterError.denied }
            }, credential: { throw ComponentAdapterError.denied })
        return try await FileHost.execute(read)
    }

    private func page(_ root: ResolvedFileLocation, action: FileLocationAction, input: CJ) async throws -> CJ {
        guard access.request == nil, [.browse, .preview, .details].contains(action),
              let operation = root.operations[action]?.definition,
              operation["effects"]?.strings == ["read"], !ComponentInvocation.needsApproval(operation, payload: .object([:]))
        else { throw ComponentAdapterError.denied }
        try root.check(in: await store.snapshot(), device: access.device)
        let reply = try await invokeLocation(root, action: action, input: input, id: UUID(),
                                             device: access.device, delivery: .init())
        guard reply["status"] == .string("ok"), let data = reply["data"] else { throw ComponentAdapterError.unavailable }
        try root.check(in: await store.snapshot(), device: access.device)
        return data
    }

    private func list(_ root: ResolvedFileLocation, query: String?,
                      selected: WorkspaceSource?) async throws -> WorkspaceCandidates {
        let ref = root.location.reference
        let grant = try WorkspaceFileGrant(page: ref.page, project: ref.project, provider: root.provider, in: access.state)
        guard grant.target == root.location.device, grant.binding.id == ref.binding,
              root.operations[.browse]?.grant == grant.stamp else { throw ComponentAdapterError.denied }
        var result = WorkspaceCandidates()
        var listing = Listing(access.request, schema: root.operations[.browse]?.definition["input"])
        while true {
            try Task.checkCancellation()
            let call = FileLocationRequest(workspace: ref.workspace, area: ref.area, project: ref.project,
                                           reference: ref, action: .browse, offset: listing.offset)
            let input = try root.browseInput(call)
            let output: CJ
            if let request = access.request {
                output = try await agentPage(root, grant: grant, input: input, request: request)
            } else {
                output = try await page(root, action: .browse, input: input)
            }
            let status = FileLocationProjection.status(output)
            guard [.available, .partial, .empty].contains(status),
                  let rows = output["items"]?.arrayValue, rows.count <= 200 else { throw ComponentAdapterError.unavailable }
            var handles = [String]()
            if root.provider == .host {
                handles = rows.compactMap { $0["handle"]?.stringValue }
                if let directory = output["directory"]?.stringValue { handles.append(directory) }
            }
            do {
                result.hits += try await matches(rows, root: root, grant: grant, query: query, selected: selected)
            } catch {
                for handle in handles { await HostFileVault.shared.revoke(handle) }
                throw error
            }
            for handle in handles { await HostFileVault.shared.revoke(handle) }
            try root.check(in: await store.snapshot(), device: access.device)
            if status == .partial { result.issues.append(.init(kind: .file, reason: .partial, area: ref.area)) }
            if selected != nil && !result.hits.isEmpty { return result }
            guard output["more"] == .bool(true) else { return result }
            guard listing.advance(output) else { break }
        }
        result.issues.append(.init(kind: .file, reason: .partial, area: ref.area))
        return result
    }

    private func matches(_ rows: [CJ], root: ResolvedFileLocation, grant: WorkspaceFileGrant,
                         query: String?, selected: WorkspaceSource?) async throws -> [WorkspaceCandidate] {
        let ref = root.location.reference
        // These tickets never enter the shared picker. No pending transaction
        // or persistent checkpoint can resurrect a selected original.
        var tickets = FileLocationTickets()
        let items = try rows.map { try ResolvedLocationItem(row: $0, provider: root.provider,
                                                            folder: "", allowed: root.location.actions) }
        let issued = try tickets.issue(items, reference: ref, device: access.device, target: grant.target)
        var hits = [WorkspaceCandidate]()
        for ticket in issued {
            try Task.checkCancellation()
            let item = try tickets.resolve(ticket.id, reference: ref, device: access.device)
            guard item.kind == "file", CloudBoundary.classify(item.name) != .credential else { continue }
            let named = access.request?.basis?.workspaceRead?.fileLocation?.item
            if selected != nil || named != nil {
                let id = try grant.source(workspace: ref.workspace, name: item.name, version: "").id
                if let named, named != id { continue }
                if let selected, selected.id != id { continue }
            }
            if let query, item.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) == nil { continue }
            let version: String
            if root.provider == .host {
                let pin = try await hostPin(item, root: root, grant: grant)
                version = try DocumentWorkspaceAdapter.hostFileVersion(pin)
            } else {
                // Apple file IDs are fresh tickets. Its revision commits to
                // device file identity and version, independent of the ticket.
                version = try TaskBasis.fingerprint([item.version, item.name])
            }
            let source = try grant.source(workspace: ref.workspace, name: item.name, version: version)
            if let selected, source != selected { continue }
            let size = item.size.map { "\($0) B" }
            let metadata = WorkspaceSearchFields([item.name, size].compactMap { $0 })
            try CloudBoundary.validate(metadata.canonical, local: true)
            // The results row already has the filename as its title. A
            // standalone metadata preview (including list-only grants) needs it.
            let preview: String
            if access.request != nil {
                preview = metadata.canonical
            } else if selected != nil {
                var pinned = root
                pinned.item = item
                preview = try await humanPreview(pinned, item: item, ticket: ticket.id) ?? metadata.lines
            } else {
                preview = size ?? ""
            }
            try CloudBoundary.validate(preview, local: true)
            hits.append(WorkspaceCandidate(source: source, title: item.name, excerpt: preview,
                                            score: item.name == query ? 10 : 3))
        }
        return hits
    }

    private func hostPin(_ item: ResolvedLocationItem, root: ResolvedFileLocation,
                         grant: WorkspaceFileGrant) async throws -> ComponentFilePin {
        guard let generation = root.binding.generation, let source = try HostFileSelection.grants(root.settings)["source"],
              root.resource == source.resource else { throw ComponentAdapterError.denied }
        let scope = HostFileScope(workspace: root.location.reference.workspace, installation: root.binding.component,
            package: root.packageKey, area: root.binding.area, epoch: root.areaEpoch, binding: root.binding.id,
            generation: generation, version: root.binding.version, device: access.device, target: grant.target,
            resource: root.resource, caller: access.request == nil ? "view" : "agent")
        let action = source.actions.contains("list") ? "list" : "read"
        let file = try await HostFileVault.shared.resolve(item.object, scope: scope, action: action)
        guard case .external(let pin) = file.source, pin.root == source.pin.root, pin.identity == source.pin.identity,
              source.pin.name == nil || source.pin == pin, pin.name?.utf8.elementsEqual(item.name.utf8) == true,
              pin.size == item.size, pin.version != nil else { throw ComponentAdapterError.denied }
        try pin.withParent { _ in }
        return pin
    }

    private func humanPreview(_ root: ResolvedFileLocation, item: ResolvedLocationItem, ticket: String) async throws -> String? {
        let ref = root.location.reference
        let action: FileLocationAction = root.provider == .host ? .preview : .details
        guard item.actions.contains(action) else { return nil }
        if action == .preview {
            guard FilePreviewSupport.supportsText(item.name),
                  (item.size ?? Int.max) <= FilePreviewSupport.textLimit else { return nil }
        }
        let call = FileLocationRequest(workspace: ref.workspace, area: ref.area, project: ref.project,
                                       reference: ref, action: action)
        let input = try root.itemInput(call, action: action, target: nil, rootVersion: nil)
        let data = try await page(root, action: action, input: input)
        let reply = try FileLocationProjection.detail(data, provider: root.provider, item: item, action: action, ticket: ticket)
        guard reply.status == .available else { throw ComponentAdapterError.conflict }
        guard let preview = reply.preview else { return nil }
        if let text = preview["text"]?.stringValue { return text }
        if preview["type"] == .string("table"), let rows = preview["rows"]?.arrayValue {
            return rows.map { $0.strings.joined(separator: "\t") }.joined(separator: "\n")
        }
        throw ComponentAdapterError.invalid
    }
}
