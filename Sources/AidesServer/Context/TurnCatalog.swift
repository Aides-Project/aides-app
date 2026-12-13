import AidesCore
import Foundation
import Vapor

struct TurnCatalog: Sendable {
    struct Skill: Sendable {
        let binding: ComponentBinding
        let package: InstalledComponent
        let entry: ComponentEntry
        let handle: String
    }
    struct Resource: Sendable {
        let binding: ComponentBinding
        let document: LibraryDocument
        let handle: String
    }
    let scope: ResolvedScope
    let registry: ComponentRegistry
    let skills: [Skill]
    let resources: [Resource]
    let notes: [ContextNote]
    let excludedRequirements: Bool

    init(state: ServerState, scope: ResolvedScope, registry: ComponentRegistry,
         selection: TurnSelection? = nil, local: Bool = true, browsing: Bool = false) throws {
        self.scope = scope
        self.registry = registry
        let allowed = Set(selection?.approved ?? [])
        let bindings = (state.bindings ?? []).filter { binding in
            binding.enabled && binding.area == scope.areaID &&
            (binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }))
        }
        var methods = [Skill]()
        var documents = [Resource]()
        for binding in bindings {
            guard let package = state.installed?[binding.component],
                  let (_, entry) = package.manifest.entries.first(where: { $0.0 == binding.kind && $0.1.id == binding.entry }) else { continue }
            if binding.kind == .connector {
                for doc in state.documents ?? [] where doc.binding == binding.id {
                    guard local || (binding.eligible && allowed.contains(doc.id)) else { continue }
                    documents.append(Resource(binding: binding, document: doc, handle: "r\(documents.count + 1)"))
                }
            } else if binding.kind == .skill {
                guard browsing || !binding.manual || selection?.skill == binding.id,
                      local || (binding.eligible && allowed.contains(binding.id)) else { continue }
                let deps = (entry.requires ?? []).allSatisfy { dep in
                    bindings.contains { $0.component == binding.component && $0.kind == .connector && "connector:" + $0.entry == dep }
                }
                if !deps { continue }
                methods.append(Skill(binding: binding, package: package, entry: entry, handle: "s\(methods.count + 1)"))
            }
        }
        if let skill = selection?.skill, !methods.contains(where: { $0.binding.id == skill }) {
            throw StorageError("Selected skill is unavailable. Check dependencies and authorization.")
        }
        guard Set(selection?.documents ?? []).isSubset(of: Set(documents.map { $0.document.id })) else {
            throw StorageError("Selected material is unavailable or has not been approved.")
        }
        skills = methods
        resources = documents
        let visible = state.context.notes.values.filter {
            scope.path.contains($0.scope) && $0.status == .confirmed && ($0.expires ?? .distantFuture) > Date()
        }
        excludedRequirements = !local && visible.contains { $0.type == .instruction && (!$0.eligible || !allowed.contains($0.id)) }
        notes = visible.filter { local || ($0.eligible && allowed.contains($0.id)) }.sorted { $0.updated > $1.updated }
    }

    func verifySources(used: [ContextCitation]?) throws {
        let ids = used.map { Set($0.map(\.location.id)) }
        for item in used ?? [] where item.kind == .memory || item.kind == .instruction {
            guard notes.contains(where: { $0.id == item.location.id && $0.version == item.location.version }) else {
                throw StorageError("Context or authorization changed. Send a new message.")
            }
        }
        for skill in skills where ids?.contains(skill.binding.id) != false {
            _ = try registry.read(skill.package, path: "component.json")
            if ids != nil { _ = try registry.read(skill.package, path: skill.entry.entry) }
        }
        for resource in resources where ids?.contains(resource.document.id) != false {
            _ = try registry.verified(resource.document)
        }
    }

    func options() -> [TurnOption] {
        var options = notes.map { TurnOption($0.id, $0.type == .instruction ? .instruction : .memory,
            $0.topic, "", eligible: $0.eligible) }
        for item in skills {
            options.append(TurnOption(item.binding.id, .skill, item.entry.name,
                item.entry.description ?? "", eligible: item.binding.eligible))
        }
        for resource in resources {
            options.append(TurnOption(resource.document.id, .reference, resource.document.name, "", eligible: resource.binding.eligible))
        }
        return options
    }

    func preview(_ id: UUID) throws -> String {
        if let note = notes.first(where: { $0.id == id }) { return note.value }
        if let item = skills.first(where: { $0.binding.id == id }) {
            let text = try registry.read(item.package, path: item.entry.entry)
            return item.entry.searchable + "\n" + String(decoding: text, as: UTF8.self)
        }
        if let resource = resources.first(where: { $0.document.id == id }) {
            return try registry.passages(resource.document).map { $0.location.position + "\n" + $0.text }.joined(separator: "\n")
        }
        throw Abort(.notFound)
    }
}

extension ServerState {
    func validateSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile) throws {
        let connection = app.cloudConnection(for: model)
        guard selection.revision == contextRevision, selection.documents.count <= 8,
              selection.approved.count <= 64, selection.modelID == model.id,
              selection.connectionID == connection?.id, selection.credentialRevision == connection?.credentialRevision
        else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        if let id = selection.reference {
            guard model.kind.isLocal, app.chats.contains(where: { source in
                source.messages.contains { $0.id == id && $0.role != .system && context.traces[id]?.restricted != true }
            }) else { throw Abort(.forbidden, reason: "Message references require a local model.") }
        }
    }
}

func registerTurnRoutes(_ api: RoutesBuilder, service: AidesService) {
    let registry = ComponentRegistry(workspace: service.host.directory)
    api.post("context", "options") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let draft = try decode(OptionsRequest.self, request)
        let chat = state.app.chats.first(where: { $0.id == draft.id }) ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try state.resolve(chat)
        let catalog = try TurnCatalog(state: state, scope: scope, registry: registry, browsing: true)
        return try json(ContextOptions(revision: scope.revision, items: catalog.options()))
    }
    api.post("context", "preview", ":id", ":revision") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let draft = try decode(OptionsRequest.self, request)
        let chat = state.app.chats.first(where: { $0.id == draft.id }) ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try state.resolve(chat)
        guard request.parameters.get("revision") == String(scope.revision) else {
            throw Abort(.conflict, reason: "Context changed. Reload and retry.")
        }
        let catalog = try TurnCatalog(state: state, scope: scope, registry: registry, browsing: true)
        let text = try catalog.preview(id(request))
        let latest = await service.store.snapshot()
        try latest.requirePairedDevice(device)
        guard latest.contextRevision == scope.revision else { throw Abort(.conflict) }
        return try json(ContextEvidence(text))
    }
    api.get("context", "source", ":id", ":key") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let task = try id(request)
        guard let key = request.parameters.get("key"), let source = state.context.traces[task]?.sources.first(where: { $0.id == key }),
              let pin = state.context.requests[task],
              let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
              let scope = try? state.resolve(chat), scope.path == pin.scope.path else { throw Abort(.notFound) }
        let location = source.location
        let catalog = try TurnCatalog(state: state, scope: scope, registry: registry, browsing: true)
        if let note = catalog.notes.first(where: { $0.id == location.id && $0.version == location.version }) {
            return try json(ContextEvidence(note.value))
        }
        if let method = catalog.skills.first(where: { $0.binding.id == location.id && $0.binding.version == location.version }) {
            let path = location.position.isEmpty ? method.entry.entry :
                "skills/" + method.entry.id + "/references/" + location.position
            let bytes = try registry.read(method.package, path: path)
            return try json(ContextEvidence(String(decoding: bytes, as: UTF8.self)))
        }
        if let doc = catalog.resources.first(where: { $0.document.id == location.id }),
           let hit = try registry.passages(doc.document).first(where: { $0.location == location }) {
            return try json(ContextEvidence(hit.text))
        }
        if let message = chat.messages.first(where: { $0.id == location.id }) {
            return try json(ContextEvidence(message.text))
        }
        throw Abort(.notFound, reason: "This source is no longer available.")
    }
    api.get("context", "trace", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        return try json(state.context.traces[try id(request)] ?? ContextTrace())
    }
}
