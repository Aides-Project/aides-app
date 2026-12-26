import AidesCore
import Foundation

/// A signed locator commits to the root's authorization and a versioned
/// object. The ticket, vault handle, name, path and bookmark never leave the
/// live listing. A fresh lookup must prove both commitments.
struct WorkspaceFileGrant {
    let binding: ComponentBinding
    let page: ComponentBinding
    let provider: FileLocationProvider
    let target: UUID
    let project: UUID?
    let account: UUID?
    let stamp: String

    init(page: UUID, project: UUID?, provider: FileLocationProvider, in state: ServerState) throws {
        let page = try state.activeBinding(page)
        let binding = try state.pageConnector(page)
        guard page.kind == .view, page.generation != nil, binding.generation != nil,
              page.projects.isEmpty || project.map(page.projects.contains) == true,
              binding.projects.isEmpty || project.map(binding.projects.contains) == true,
              project == nil || state.app.projects.contains(where: { $0.id == project && $0.areaID == binding.area }),
              let settings = state.components.settings[binding.id],
              state.connectionEnabled(for: binding.id) else { throw ComponentAdapterError.denied }
        switch provider {
        case .host:
            guard let grant = try HostFileSelection.grants(settings)["source"], grant.metric == nil,
                  let target = grant.target, target == state.devices?.host,
                  grant.binding == binding.id, grant.entry == binding.entry,
                  grant.area == binding.area, grant.installation == binding.component,
                  settings["resources"]?.strings.contains(grant.resource) == true,
                  grant.actions.contains("list") || (grant.pin.name != nil && grant.actions.contains("read"))
            else { throw ComponentAdapterError.denied }
            self.target = target
        case .apple:
            guard let apple = settings["apple"], apple["profile"] == .string("apple.files"),
                  apple["revision"]?.intValue == binding.version, apple["grant"]?.uuid != nil,
                  apple["actions"]?.strings.contains("browse") == true,
                  let target = apple["device"]?.uuid else { throw ComponentAdapterError.denied }
            self.target = target
        default: throw ComponentAdapterError.denied
        }
        try state.requirePairedDevice(target)
        self.binding = binding
        self.page = page
        self.provider = provider
        self.project = project
        self.account = settings["connection"]?.uuid
        self.stamp = try state.pageGrant(page, binding)
    }

    /// A page capability cannot establish Agent access. Check the installed
    /// operation, the exact resource and the independent frozen ceiling.
    func agentListing(in state: ServerState) throws -> CJ {
        guard provider == .host, account == nil, !binding.manual, !page.manual,
              let settings = state.components.settings[binding.id],
              let resource = try HostFileSelection.grants(settings)["source"]?.resource,
              let package = state.installed?[binding.component],
              let sources = package.definition(page)?["dataSources"]?.list,
              let listing = try ComponentContextRead.available(binding, package: package, state: state, basis: nil, offset: 0)
                .first(where: { item in
                    guard let execution = item.fileExecution else { return false }
                    return execution["capability"] == .string("file") && execution["action"] == .string("list") &&
                        (execution["profile"] == nil || execution["profile"]?["id"] == .string("list")) &&
                        item.descriptor["resources"]?.strings.contains(resource) == true &&
                        sources.contains { $0["operation"] == .string(item.id) }
                }) else { throw ComponentAdapterError.denied }
        return listing.descriptor
    }

    static func frozen(in state: ServerState) -> [String: String] {
        var result = [String: String]()
        for page in state.bindings ?? [] where page.kind == .view {
            guard let connector = state.components.settings[page.id]?["connector"]?.uuid,
                  state.components.settings[connector]?["fileGrants"]?["source"] != nil,
                  let grant = try? Self(page: page.id, project: page.projects.first, provider: .host, in: state),
                  (try? grant.agentListing(in: state)) != nil else { continue }
            result[page.id.uuidString] = grant.stamp
        }
        return result
    }

    func permitsAgent(frozen: [String: String], in state: ServerState) -> Bool {
        frozen[page.id.uuidString] == stamp && (try? agentListing(in: state)) != nil
    }

    func source(workspace: UUID, name: String, version: String) throws -> WorkspaceSource {
        let position = provider.rawValue + ":" + page.id.uuidString + ":" + version
        let locator = try TaskBasis.fingerprint([binding.id.uuidString, provider.rawValue, name])
        return try WorkspaceSource(workspace: workspace, area: binding.area, project: project, kind: .file,
            id: OperationGateway.operationID(locator), version: binding.version, position: position,
            fingerprint: TaskBasis.fingerprint([stamp, position]), binding: binding.id, generation: binding.generation,
            account: account, device: target, localOnly: true)
    }

    static func resolve(_ source: WorkspaceSource, in state: ServerState) throws -> Self {
        let parts = source.position.split(separator: ":")
        guard source.kind == .file, source.localOnly, source.workspace == state.workspaceID,
              source.chat == nil, parts.count == 3, parts[2].utf8.count == 64,
              let provider = FileLocationProvider(rawValue: String(parts[0])),
              let page = UUID(uuidString: String(parts[1])) else { throw ComponentAdapterError.denied }
        let grant = try Self(page: page, project: source.project, provider: provider, in: state)
        guard grant.binding.id == source.binding, grant.binding.generation == source.generation,
              grant.binding.area == source.area, grant.binding.version == source.version,
              grant.account == source.account, grant.target == source.device,
              try TaskBasis.fingerprint([grant.stamp, source.position]) == source.fingerprint
        else { throw ComponentAdapterError.denied }
        return grant
    }
}

extension DocumentWorkspaceAdapter {
    /// A picker can encode the same directory URL with or without a final
    /// slash. Commit to its filesystem path and descriptor identity, not URL
    /// presentation. Keep the exact leaf and its full inode/time stamp.
    static func hostFileVersion(_ pin: ComponentFilePin) throws -> String {
        guard pin.root.isFileURL, let name = pin.name, let version = pin.version else {
            throw ComponentAdapterError.denied
        }
        return try TaskBasis.fingerprint(["host-file-v1", pin.root.path, pin.identity, name, version, String(pin.size)])
    }

    /// Used after the owner task enumerates its own host handles. Never accept
    /// a model-provided path, stale handle, equal filename or digest alone.
    static func matchesHostFile(_ source: WorkspaceSource, pin: ComponentFilePin) throws -> Bool {
        guard source.kind == .file, source.localOnly, source.position.hasPrefix("host:"),
              let binding = source.binding, let name = pin.name, pin.version != nil else { return false }
        return try source.position.hasSuffix(":" + hostFileVersion(pin)) &&
            OperationGateway.operationID(TaskBasis.fingerprint([binding.uuidString, "host", name])) == source.id
    }
}
