import AidesCore
import Foundation
import Vapor

extension ComponentRegistry {
    func apply(_ edit: ComponentEdit, device: UUID, state: inout ServerState) throws -> [URL] {
        try state.editContext(edit.revision, device: device)
        var deleted = [URL]()
        func removeLibraries(_ bindings: Set<UUID>, state: inout ServerState) {
            deleted += (state.documents ?? []).filter { bindings.contains($0.binding) }.map { file($0.id) }
            state.documents?.removeAll { bindings.contains($0.binding) }
            state.bindings?.removeAll { bindings.contains($0.id) }
        }
        switch edit.change {
        case .install(let id): try install(staged(id), state: &state)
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
                    _ = try passages(doc)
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
    let registry = ComponentRegistry(workspace: service.host.directory)
    api.get("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        return try json(registry.catalog(state))
    }
    api.post("context", "components") { request in
        let device = try await service.authenticatedDevice(request)
        let edit = try decode(ComponentEdit.self, request)
        do {
            let removed = try await service.store.update { state in
                try registry.apply(edit, device: device, state: &state)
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
                registry.index((state.documents ?? []).filter { $0.version == edit.revision + 1 }, store: service.store)
            }
            return try json(registry.catalog(state))
        } catch let error as StorageError { throw Abort(.badRequest, reason: error.localizedDescription) }
        catch let error as Abort { throw error }
        catch { throw Abort(.badRequest, reason: "Could not import or update component data.") }
    }
}
