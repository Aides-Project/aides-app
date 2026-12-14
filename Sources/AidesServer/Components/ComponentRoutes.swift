import AidesCore
import Foundation
import Vapor

/// Only paired configuration edits and startup installation of the bundled
/// package can modify component data. No Run authorizes administration.
struct ComponentAdministration: ~Copyable {
    fileprivate let workspace: URL
    fileprivate let identity: UUID
    fileprivate let device: UUID?
    fileprivate let expiry: ContinuousClock.Instant

    func check(_ registry: ComponentRegistry, in state: ServerState) throws {
        try Task.checkCancellation()
        guard registry.workspace == workspace, state.workspaceID == identity, ContinuousClock.now < expiry
        else { throw StorageError("Component access expired.") }
        if let device { try state.requirePairedDevice(device) }
    }
}

extension OperationGateway {
    func apply(_ edit: ComponentEdit, device: UUID, state: inout ServerState) throws -> [URL] {
        let scope = try policy.page(device, in: state)
        return try observed("component_edit", scope: scope, key: TaskBasis.fingerprint(edit)) {
            let grant = ComponentAdministration(workspace: registry.workspace, identity: scope.workspace,
                                                device: device, expiry: .now + .seconds(30))
            return try registry.apply(edit, device: device, state: &state, using: grant)
        }
    }

    func bootstrap(_ store: StateStore<ServerState>) async throws {
        let snapshot = await store.snapshot()
        guard let workspace = snapshot.workspaceID else { throw StorageError("Missing workspace identity.") }
        if snapshot.installed == nil, let binary = Bundle.main.executableURL,
           binary.deletingLastPathComponent().lastPathComponent == "Helpers" {
            let bundled = binary.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Resources/Components/library")
            let scope = OperationScope(workspace: workspace, device: nil)
            if let package = try? observed("bundled_component", scope: scope, key: "library", { try LocalImport(at: bundled) }) {
                try await store.update { state in
                    guard state.installed == nil else { return }
                    let grant = ComponentAdministration(workspace: registry.workspace, identity: workspace,
                                                        device: nil, expiry: .now + .seconds(30))
                    try registry.install(package, state: &state, using: grant)
                }
            }
        }
        let current = await store.snapshot()
        let invalid = Set(try inventory(current, device: nil).invalid)
        if !invalid.isEmpty {
            try await store.update { state in
                for i in (state.bindings ?? []).indices {
                    guard let binding = state.bindings?[i], invalid.contains(binding.component), binding.enabled,
                          state.installed?[binding.component]?.generation == current.installed?[binding.component]?.generation
                    else { continue }
                    state.bindings?[i].enabled = false
                    state.bindings?[i].version += 1
                    state.contextRevision = (state.contextRevision ?? 0) + 1
                }
            }
        }
        index(await store.snapshot().documents ?? [], store: store)
    }
}

extension ComponentRegistry {
    private func staged(_ id: UUID) throws -> LocalImport {
        let file = data.appending(path: id.uuidString + ".json")
        let bytes = try LocalImport.read(file, limit: 18_000_000)
        try FileManager.default.removeItem(at: file)
        return try JSONDecoder().decode(LocalImport.self, from: bytes)
    }


    fileprivate func apply(_ edit: ComponentEdit, device: UUID, state: inout ServerState,
                           using grant: borrowing ComponentAdministration) throws -> [URL] {
        try grant.check(self, in: state)
        try state.editContext(edit.revision, device: device)
        var deleted = [URL]()
        func removeLibraries(_ bindings: Set<UUID>, state: inout ServerState) {
            deleted += (state.documents ?? []).filter { bindings.contains($0.binding) }.map { file($0.id) }
            state.documents?.removeAll { bindings.contains($0.binding) }
            state.bindings?.removeAll { bindings.contains($0.id) }
        }
        switch edit.change {
        case .install(let id): try install(staged(id), state: &state, using: grant)
        case .uninstall(let id, let areas):
            let bindings = (state.bindings ?? []).filter { $0.component == id }
            guard state.installed?[id] != nil, Set(areas) == Set(bindings.map(\.area)) else { throw Abort(.conflict) }
            removeLibraries(Set(bindings.map(\.id)), state: &state)
            state.installed?[id] = nil
            deleted.append(root.appending(path: id))
        case .bind(let binding): try state.bind(binding)
        case .remove(let id): removeLibraries([id], state: &state)
        case .deleteDocument(let id):
            guard state.documents?.contains(where: { $0.id == id }) == true else { throw Abort(.notFound) }
            state.documents?.removeAll { $0.id == id }
            deleted.append(file(id))
        case .importFiles(let binding, let token):
            guard state.bindings?.contains(where: { $0.id == binding && $0.kind == .connector && $0.enabled }) == true
            else { throw Abort(.forbidden) }
            let batch = try staged(token)
            try LocalImport.makeDirectory(data.appending(path: "Libraries"))
            var documents = state.documents ?? []
            var written = [URL]()
            do {
                for (name, bytes) in batch.files.sorted(by: { $0.key < $1.key }) {
                    guard !name.contains("/"), !name.contains("\\"), name.count <= 255,
                          LocalImport.formats.contains((name as NSString).pathExtension.lowercased()) else { throw Abort(.badRequest) }
                    let doc = LibraryDocument(binding: binding, name: name, digest: LocalImport.digest(bytes), version: edit.revision + 1)
                    try bytes.write(to: file(doc.id), options: .withoutOverwriting)
                    written.append(file(doc.id))
                    _ = try Passage.parse(doc, bytes: bytes)
                    for old in documents where old.binding == binding && old.name == name { deleted.append(file(old.id)) }
                    documents.removeAll { $0.binding == binding && $0.name == name }
                    documents.append(doc)
                }
                state.documents = documents
            } catch {
                for url in written { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
        return deleted
    }
}

func registerComponentRoutes(_ api: RoutesBuilder, service: AidesService) {
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
    api.get("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        return try json(gateway.inventory(state, device: device))
    }
    api.post("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let edit = try decode(ComponentEdit.self, request)
        do {
            let removed = try await service.store.update { state in
                try gateway.apply(edit, device: device, state: &state)
            }
            for url in removed where url.deletingLastPathComponent().resolvingSymlinksInPath().path == url.deletingLastPathComponent().path {
                try? FileManager.default.removeItem(at: url)
                if UUID(uuidString: url.lastPathComponent) != nil {
                    try? FileManager.default.removeItem(at: url.appendingPathExtension("fts5"))
                }
            }
            let state = await service.store.snapshot()
            try state.requirePairedDevice(device)
            if case .importFiles = edit.change {
                gateway.index((state.documents ?? []).filter { $0.version == edit.revision + 1 }, store: service.store)
            }
            return try json(gateway.inventory(state, device: device))
        } catch let error as StorageError { throw Abort(.badRequest, reason: error.localizedDescription) }
        catch let error as Abort { throw error }
        catch { throw Abort(.badRequest, reason: "Could not import or update component data.") }
    }
}
