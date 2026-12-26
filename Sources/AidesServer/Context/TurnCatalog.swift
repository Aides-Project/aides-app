import AidesCore
import Foundation
import Vapor

struct TurnCatalog: Sendable {
    typealias Skill = BoundSkill
    typealias Resource = BoundDocument

    /// nil means discovery. A dispatch check or citation resolves only its own
    /// metadata, including the connectors required by its selected methods.
    struct Filter {
        var documents = Set<UUID>()
        var operations = Set<UUID>()
        var skills = Set<UUID>()
        var notes: Set<UUID>? = []

        init(_ uses: Set<SourceUse>) {
            for use in uses {
                switch use {
                case .operation(let location, _): operations.insert(location.id)
                case .document(let id, _, _): documents.insert(id)
                case .skill(let id, _, _): skills.insert(id)
                case .note(let id, _): notes?.insert(id)
                case .memoryAvailable: notes = nil
                default: break
                }
            }
        }

        mutating func include(_ selection: TurnSelection?) {
            if let skill = selection?.skill { skills.insert(skill) }
            documents.formUnion(selection?.documents ?? [])
        }
    }

    let scope: ResolvedScope
    let operations: [ComponentContextRead]
    let skills: [Skill]
    let resources: [Resource]
    let notes: [ContextNote]
    let excludedRequirements: Bool

    fileprivate init(state: ServerState, scope: ResolvedScope,
         selection: TurnSelection? = nil, local: Bool = true, browsing: Bool = false,
         basis: TaskBasis? = nil, requireSelections: Bool = true, checking: Filter? = nil) throws {
        self.scope = scope
        let allowed = Set(selection?.approved ?? [])
        var filter = checking
        if requireSelections { filter?.include(selection) }
        let includeOperations = (browsing || basis?.operationGrants != nil) && scope.areaID != nil && filter?.operations.isEmpty != true
        let includeDocuments = scope.areaID != nil && filter?.documents.isEmpty != true
        let includeSkills = scope.areaID != nil && filter?.skills.isEmpty != true
        var byBinding = [UUID:[LibraryDocument]]()
        if includeDocuments {
            for connector in state.bindings ?? [] where connector.kind == .connector && connector.area == scope.areaID {
                let copies = state.contextDocuments(connector,local:local).filter { filter?.documents.contains($0.id) != false }
                if !copies.isEmpty { byBinding[connector.id] = copies }
            }
        }
        // A paused peer must not turn an ambiguous local choice into an
        // implicit grant for the remaining personal account (or a fork).
        // The authenticated picker can still explicitly select that account.
        var restricted = Set<String>()
        if includeOperations, !browsing, local, let basis, basis.operationGrants?.isEmpty == false {
            for peer in state.bindings ?? [] where peer.kind == .connector && peer.area == scope.areaID &&
                (peer.projects.isEmpty || peer.projects.contains(where: { $0 == scope.projectID })) {
                guard let connection = state.components.settings[peer.id]?["connection"]?.uuid,
                      let family = state.installed?[peer.component]?.manifest.id,
                      state.accountState(connection) != .active ||
                        (!peer.enabled && state.accounts.links[connection]?.recovery != nil)
                else { continue }
                restricted.insert(family + "/" + peer.entry)
            }
        }
        let bindings = (includeSkills || includeDocuments || includeOperations ? state.bindings ?? [] : []).filter { binding in
            guard binding.enabled, state.componentsAllowed(binding), state.bindingInTime(binding.id), binding.area == scope.areaID,
                  basis == nil || basis?.componentEpoch == state.components.areaEpochs?[binding.area],
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }) else { return false }
            switch binding.kind {
            case .skill: guard filter?.skills.contains(binding.id) != false else { return false }
            case .connector: guard includeSkills || byBinding[binding.id] != nil || (includeOperations && filter?.operations.contains(binding.id) != false) else { return false }
            default: return false
            }
            guard let package = state.installed?[binding.component] else { return false }
            return basis?.allows(binding, package: package) != false
        }
        var available = [ComponentContextRead]()
        var methods = [Skill]()
        var documents = [Resource]()
        for binding in bindings.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard let package = state.installed?[binding.component],
                  let (_, entry) = package.manifest.entries.first(where: { $0.0 == binding.kind && $0.1.id == binding.entry }) else { continue }
            if binding.kind == .connector {
                if includeOperations, filter?.operations.contains(binding.id) != false,
                   !restricted.contains(package.manifest.id + "/" + binding.entry) ||
                    basis?.selectedConnectors?.contains(binding.id) == true {
                    available += try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: available.count)
                }
                for doc in byBinding[binding.id] ?? [] {
                    if let choice = selection?.canvasSummary {
                        guard binding.id == choice.bindingID, doc.id == choice.documentID,
                              doc.version == choice.version else { continue }
                    }
                    guard basis?.allows(doc) != false, local || (binding.eligible && allowed.contains(doc.id)) else { continue }
                    guard !documents.contains(where:{ $0.document.id == doc.id }) else { continue }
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
        if requireSelections, let skill = selection?.skill, !methods.contains(where: { $0.binding.id == skill }) {
            throw StorageError("Selected skill is unavailable. Check dependencies and authorization.")
        }
        guard !requireSelections || Set(selection?.documents ?? []).isSubset(of: Set(documents.map { $0.document.id })) else {
            throw StorageError("Selected material is unavailable or has not been approved.")
        }
        if let selected = basis?.selectedConnectors, filter == nil, requireSelections,
           !Set(selected).isSubset(of: Set(available.map(\.binding.id))) {
            throw StorageError("Selected component is unavailable. Check its permissions and select it again.")
        }
        operations = available
        skills = methods
        resources = documents
        let candidates = filter?.notes?.compactMap { state.context.notes[$0] } ?? Array(state.context.notes.values)
        let visible = candidates.filter {
            scope.path.contains($0.scope) && $0.status == .confirmed && ($0.expires ?? .distantFuture) > Date()
        }
        excludedRequirements = !local && visible.contains { $0.type == .instruction && (!$0.eligible || !allowed.contains($0.id)) }
        notes = visible.filter {
            basis?.allows($0) != false && (local || ($0.eligible && allowed.contains($0.id)))
        }.sorted { $0.updated > $1.updated }
    }

    func resource(_ id: UUID, version: Int) throws -> Resource {
        guard let entry = resources.first(where: { $0.document.id == id && $0.document.version == version }) else {
            throw StorageError("The document or its binding changed. Review the selection again.")
        }
        return entry
    }

    func skill(_ id: UUID, version: Int) throws -> Skill {
        guard let entry = skills.first(where: { $0.binding.id == id && $0.binding.version == version }) else {
            throw StorageError("The skill or its binding changed. Review the selection again.")
        }
        return entry
    }

    func options() -> [TurnOption] {
        var options = notes.map { TurnOption($0.id, $0.type == .instruction ? .instruction : .memory,
            $0.topic, "", eligible: $0.eligible) }
        for item in skills {
            options.append(TurnOption(item.binding.id, .skill, item.entry.name,
                item.entry.description ?? "", eligible: item.binding.eligible))
        }
        for resource in resources {
            options.append(TurnOption(resource.document.id, .reference, resource.document.name, "",
                                      eligible: resource.binding.eligible, version: resource.document.version,
                                      canvasBindingID: resource.document.name.lowercased().hasSuffix(".csv")
                                          ? resource.binding.id : nil))
        }
        let cloudCandidates = Set(operations.compactMap { item in
            item.descriptor["execution"]?["adapter"] == .string("cli") ? nil : item.binding.id
        })
        var seen = Set<UUID>()
        for op in operations where seen.insert(op.binding.id).inserted {
            options.append(TurnOption(op.binding.id, .progress, op.choiceTitle, "",
                                      eligible: op.binding.eligible && cloudCandidates.contains(op.binding.id), version: op.binding.version))
        }
        return options
    }
}
extension OperationGateway {
    func runCatalog(for request: ContextRequest, in state: ServerState, local: Bool,
                    checking: TurnCatalog.Filter?) throws -> (OperationScope, TurnCatalog) {
        let subject = try policy.scope(for: request, in: state)
        guard let model = state.app.models.first(where: { $0.id == request.modelID }), model.kind.isLocal == local else {
            throw StorageError("The selected model changed.")
        }
        let catalog = try observed("run_catalog", scope: subject, key: String(request.cutoff)) {
            try TurnCatalog(state: state, scope: request.scope, selection: request.selection, local: local,
                            basis: request.basis, checking: checking)
        }
        return (subject, catalog)
    }

    func resolveCitation(_ task: UUID, key: String, device: UUID, in state: ServerState) throws -> CitationTarget {
        _ = try policy.page(device, in: state)
        return try state.citation(task, key: key)
    }

    func options(_ draft: OptionsRequest, device: UUID, in state: ServerState,
                 target: UUID? = nil) throws -> TurnCatalog {
        var subject = try policy.page(device, in: state)
        let chat = state.app.chats.first(where: { $0.id == draft.id }) ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try state.resolve(chat)
        subject.chat = scope.chatID
        subject.area = scope.areaID
        subject.project = scope.projectID
        var filter = TurnCatalog.Filter([])
        if let target {
            filter.notes?.insert(target)
            filter.documents.insert(target)
            filter.skills.insert(target)
            filter.operations.insert(target)
        }
        return try observed("page_catalog", scope: subject, target: target, key: String(scope.revision)) {
            try TurnCatalog(state: state, scope: scope, browsing: true, checking: target == nil ? nil : filter)
        }
    }
}

extension ServerState {
    func validateSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile) throws {
        let connection = app.cloudConnection(for: model)
        guard selection.revision == contextRevision, selection.documents.count <= 8,
              selection.acceptsAnalysis(local: model.kind.isLocal),
              selection.canvasSummary == nil || hasCanvasSelection(selection, chat: chat, model: model),
              selection.approved.count <= 64, selection.modelID == model.id,
              selection.connectionID == connection?.id, selection.credentialRevision == connection?.credentialRevision
        else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        // Freeze cannot silently discard a selected account that has gone
        // away (for example, an expiry between choosing and submitting).
        let approved = Set(selection.approved)
        let scope = try resolve(chat)
        for binding in bindings ?? [] where binding.kind == .connector && approved.contains(binding.id) {
            guard binding.area == scope.areaID, binding.enabled, componentsAllowed(binding), bindingInTime(binding.id),
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == chat.projectID }),
                  model.kind.isLocal || (selection.lookup && binding.eligible),
                  components.settings[binding.id]?["connection"]?.uuid.map(accountState) ?? .active == .active
            else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        }
        if let id = selection.reference {
            guard model.kind.isLocal, app.chats.contains(where: { source in
                source.archivedAt == nil && source.messages.contains { $0.id == id && $0.role != .system && context.traces[id]?.restricted != true }
            }) else { throw Abort(.forbidden, reason: "Message references require a local model.") }
        }
    }
}

/// Resolve exactly the source attached to a persisted citation. Revocation of
/// one citation must not authorize another, or invalidate unrelated evidence.
enum CitationTarget {
    case text(String)
    case document(TurnCatalog.Resource, SourceLocation)
    case method(TurnCatalog.Skill, String?, Bool)
}

extension ServerState {
    func citation(_ task: UUID, key: String) throws -> CitationTarget {
        let invalid = StorageError("This source is no longer available.")
        guard let source = context.traces[task]?.sources.first(where: { $0.id == key }),
              let pin = context.requests[task], pin.taskID == task,
              let work = runs.first(where: { $0.id == task && $0.status == .completed }),
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              let index = chat.messages.firstIndex(where: { $0.id == pin.origin }),
              let provider = pin.basis?.target.provider ?? app.models.first(where: { $0.id == pin.modelID })?.kind,
              pin.accepts(try resolve(chat)) else { throw invalid }
        try requirePairedDevice(pin.deviceID)
        let location = source.location
        let local = provider.isLocal
        var filter = TurnCatalog.Filter([])
        switch source.kind {
        case .memory, .instruction: filter.notes?.insert(location.id)
        case .skill: filter.skills.insert(location.id)
        case .reference:
            filter.operations.insert(location.id)
            filter.documents.insert(location.id)
            filter.skills.insert(location.id)
        default: break
        }
        let catalog = try TurnCatalog(state: self, scope: pin.scope, selection: pin.selection,
                                      local: local, basis: pin.basis, requireSelections: false, checking: filter)
        switch source.kind {
        case .instruction, .memory:
            guard let note = catalog.notes.first(where: { $0.id == location.id && $0.version == location.version }),
                  (note.type == .instruction) == (source.kind == .instruction) else { throw invalid }
            return .text(note.value)
        case .skill:
            return .method(try catalog.skill(location.id, version: location.version), nil, local)
        case .reference:
            if location.position == "record", pin.selection?.record == location.id,
               let item = try RecordEvidence.shared.read(pin,state:self,local:local) { return .text(item.text) }
            if location.position.hasPrefix("operation/") {
                let parts = location.position.split(separator:"/")
                guard parts.count == 4, let revision = Int(parts[2]), parts[3].count == 64,
                      let operation = catalog.operations.first(where: {
                          $0.binding.id == location.id && $0.binding.version == location.version &&
                          $0.id == parts[1] && ($0.revision ?? -1) == revision
                      }) else { throw invalid }
                // A citation confirms provenance, never re-executes model input.
                return .text(operation.title + "\nSHA-256 " + parts[3])
            }
            if pin.selection?.reference == location.id, let reference = try selectedReference(pin, local: local) {
                return .text(reference.text)
            }
            if local, let method = catalog.skills.first(where: { $0.binding.id == location.id }),
               method.binding.version == location.version, method.supplementNames.contains(location.position) {
                return .method(method, location.position, true)
            }
            return .document(try catalog.resource(location.id, version: location.version), location)
        case .history:
            let history = ChatHistory(self, chat: chat, before: index, work: work, local: local)
            guard context.forgotten[location.id] == nil,
                  let message = (history.earlier + history.recent).first(where: { $0.id == location.id }) else { throw invalid }
            return .text(message.text)
        default: throw invalid
        }
    }
}

func registerTurnRoutes(_ api: RoutesBuilder, service: AidesService) {
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
    api.post("context", "options") { request in
        let device = try await service.authenticatedDevice(request)
        let draft = try decode(OptionsRequest.self, request)
        let state = await service.store.snapshot()
        let catalog = try gateway.options(draft, device: device, in: state)
        let issues = state.unavailableAccountTools(in: catalog.scope)
        return try json(ContextOptions(revision: catalog.scope.revision, items: catalog.options(),
                                       unavailableAccounts: issues.isEmpty ? nil : issues,
                                       supportsDocumentAnalysis: true))
    }
    api.post("context", "preview", ":id", ":revision") { request in
        let device = try await service.authenticatedDevice(request)
        let draft = try decode(OptionsRequest.self, request)
        let key = try id(request)
        let state = await service.store.snapshot()
        let text = try gateway.preview(draft, target: key, revision: request.parameters.get("revision"),
                                       device: device, in: state)
        let latest = await service.store.snapshot()
        let persisted = state.app.chats.contains { $0.id == draft.id }
        let current = try gateway.options(draft, device: device, in: latest, target: key)
        guard !persisted || latest.app.chats.contains(where: { $0.id == draft.id }),
              request.parameters.get("revision") == String(current.scope.revision),
              try state.resolve(state.app.chats.first(where: { $0.id == draft.id }) ??
                Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)) == current.scope,
              current.options().contains(where: { $0.id == key }) else {
            throw Abort(.conflict, reason: "Context changed. Reload and retry.")
        }
        return try json(ContextEvidence(text))
    }
    api.get("context", "source", ":id", ":key") { request in
        let device = try await service.authenticatedDevice(request)
        let task = try id(request)
        guard let key = request.parameters.get("key") else { throw Abort(.notFound) }
        do {
            let text = try gateway.citation(task, key: key, device: device, in: await service.store.snapshot())
            let latest = await service.store.snapshot()
            _ = try gateway.resolveCitation(task, key: key, device: device, in: latest)
            if request.query[String.self, at: "display"] == "citation" {
                return try json(latest.sourcePanel(task: task, key: key, device: device, text: text))
            }
            return try json(ContextEvidence(text))
        } catch {
            throw Abort(.notFound, reason: "This source is no longer available.")
        }
    }
    api.get("context", "trace", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        return try json(gateway.trace(id(request), device: device, in: await service.store.snapshot()))
    }
}
