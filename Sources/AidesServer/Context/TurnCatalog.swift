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
    private let areaSkills: Set<UUID>

    func canLoad(_ method: Skill) -> Bool {
        !method.binding.manual || areaSkills.contains(method.binding.id)
    }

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
                  basis == nil || basis?.epoch(for: binding) == state.componentEpoch(binding),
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
        var ordinarySkills = Set<UUID>()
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
                    if let choice = selection?.reportCanvas, doc.id == choice.documentID {
                        guard choice.bindingID == binding.id, choice.version == doc.version else { continue }
                    }
                    guard basis?.allows(doc) != false, local || (binding.eligible && allowed.contains(doc.id)) else { continue }
                    guard !documents.contains(where:{ $0.document.id == doc.id }) else { continue }
                    documents.append(Resource(binding: binding, document: doc, handle: "r\(documents.count + 1)"))
                }
            } else if binding.kind == .skill {
                let ordinary = basis?.permitsAreaSkill(binding.id) == true
                guard browsing || ordinary || !binding.manual || selection?.skill == binding.id,
                      local || (binding.eligible && (ordinary || allowed.contains(binding.id))) else { continue }
                let deps = (entry.requires ?? []).allSatisfy { dep in
                    bindings.contains { $0.component == binding.component && $0.kind == .connector && "connector:" + $0.entry == dep }
                }
                if !deps { continue }
                if ordinary { ordinarySkills.insert(binding.id) }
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
        areaSkills = ordinarySkills
        skills = methods
        resources = documents
        let candidates = filter?.notes?.compactMap { state.context.notes[$0] } ?? Array(state.context.notes.values)
        let visible = candidates.filter {
            scope.path.contains($0.scope) && $0.availableForRead(through: state.app.revision)
        }
        let permitted = visible.filter { note in
            guard basis?.allows(note) != false,
                  local || (note.eligible && allowed.contains(note.id)) else { return false }
            let level = note.modelContentLevel
            return level != .credential && (local || level == .ordinary)
        }
        excludedRequirements = !local && visible.contains { note in
            note.type == .instruction && !permitted.contains { $0.id == note.id }
        }
        notes = permitted.sorted { $0.updated > $1.updated }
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
            $0.topic, "", eligible: $0.eligible && $0.modelContentLevel == .ordinary,
            version: $0.version, displayScope: $0.scope) }
        for item in skills {
            options.append(TurnOption(item.binding.id, .skill, item.entry.name,
                item.entry.description ?? "", eligible: item.binding.eligible,
                displayScope: .area(item.binding.area)))
        }
        for resource in resources {
            options.append(TurnOption(resource.document.id, .reference, resource.document.name, "",
                                      eligible: resource.binding.eligible, version: resource.document.version,
                                      canvasBindingID: resource.document.name.lowercased().hasSuffix(".csv")
                                          ? resource.binding.id : nil, displayScope: .area(resource.binding.area)))
        }
        let cloudCandidates = Set(operations.compactMap { item in
            item.descriptor["execution"]?["adapter"] == .string("cli") ? nil : item.binding.id
        })
        var seen = Set<UUID>()
        for op in operations where seen.insert(op.binding.id).inserted {
            options.append(TurnOption(op.binding.id, .progress, op.choiceTitle, "",
                                      eligible: op.binding.eligible && cloudCandidates.contains(op.binding.id),
                                      version: op.binding.version, displayScope: .area(op.binding.area)))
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
    func reviewInterval(_ draft: OptionsRequest, device: UUID) throws -> [WorkspaceSource] {
        guard let range = draft.reviewInterval, draft.id == range.chat,
              let chat = app.chats.first(where: { $0.id == draft.id }),
              draft.area == chat.areaID, draft.project == chat.projectID,
              let model = app.models.first(where: { $0.id == range.route.modelID }),
              let start = range.start(in: chat),
              let picks = try? MemoryWorkspaceAdapter().reviewedSources(range, device: device, state: self)
        else { throw Abort(.conflict, reason: "Review this conversation range again.") }
        // Reject even before confirmation if the raw text alone can't fit.
        // The actual question and rendered reference wrappers are measured
        // later by the normal reply planner and provider checks.
        let minimum = chat.messages[start..<(start + range.ids.count)].reduce(0) {
            $0 + $1.text.utf8.count / 2
        }
        guard minimum <= ContextBudget(model: model, purpose: .reply).limit else {
            throw Abort(.payloadTooLarge, reason: "Select a shorter conversation range.")
        }
        return picks
    }

    // Cloud approval IDs share a namespace with optional component offers.
    // Resolve only the IDs on this request. An unknown ID may have been a
    // withdrawn note, and an ambiguous one cannot authorize both sources.
    func selectedCloudNotes(_ approved: Set<UUID>, in scope: ResolvedScope, through cutoff: Int) throws -> [ContextNote] {
        guard !approved.isEmpty else { return [] }
        let changed = Abort(.conflict, reason: "Context changed. Review this selection again.")
        var remaining = approved
        for binding in bindings ?? [] where binding.kind == .connector || binding.kind == .skill {
            if remaining.remove(binding.id) != nil, context.notes[binding.id] != nil { throw changed }
        }
        guard !remaining.isEmpty else { return [] }
        for document in documents ?? [] where remaining.contains(document.id) {
            guard context.notes[document.id] == nil else { throw changed }
            remaining.remove(document.id)
        }
        return try remaining.map { id in
            guard let note = context.notes[id], note.id == id, scope.path.contains(note.scope),
                  note.availableForRead(through: cutoff), note.eligible, note.modelContentLevel == .ordinary
            else { throw changed }
            return note
        }
    }

    func validateSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile, device: UUID? = nil) throws {
        let connection = app.cloudConnection(for: model)
        if let limit = selection.executionTokenLimit {
            guard limit > 0, chat.role == .task, !selection.limitedToMessage, selection.selectedOnly != true,
                  selection.delivery == nil, selection.chatBrowse == nil, selection.agentTools == nil,
                  selection.subagents != true || selection.sharedSubagentInput?.continuing == true
            else { throw Abort(.badRequest, reason: "Invalid execution budget for this turn.") }
        }
        if selection.subagents == true {
            guard SubagentGrant.available, selection.lookup, selection.permitsSubagents(local: model.kind.isLocal),
                  selection.sharedSubagentInput?.continuing != true || chat.role == .task,
                  model.kind.supportsChat, selection.preferenceRevision == app.settings.preferenceRevision
            else { throw Abort(.conflict, reason: "Review the model and sources for these read-only checks.") }
        }
        if selection.preferredName != nil {
            guard selection.compatibleWithPreferredName, model.kind.supportsPreferredName,
                  selection.preferenceRevision == app.settings.preferenceRevision else { throw Abort(.forbidden) }
        }
        if selection.messageOnly == true {
            guard selection.compatibleWithMessageOnly, selection.preferenceRevision == app.settings.preferenceRevision
            else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        }
        guard selection.revision == contextRevision, selection.documents.count <= 8,
              selection.acceptsAnalysis(local: model.kind.isLocal),
              selection.acceptsReport(local: model.kind.isLocal),
              selection.reportCanvas == nil || hasReportCanvasSelection(selection, chat: chat, model: model),
              selection.canvasSummary == nil || hasCanvasSelection(selection, chat: chat, model: model),
              selection.approved.count <= 64, selection.modelID == model.id,
              selection.connectionID == connection?.id, selection.credentialRevision == connection?.credentialRevision
        else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        // Freeze cannot silently discard a selected account that has gone
        // away (for example, an expiry between choosing and submitting).
        let approved = Set(selection.approved)
        let scope = try resolve(chat)
        if !model.kind.isLocal {
            _ = try selectedCloudNotes(approved, in: scope, through: app.revision)
        }
        for binding in bindings ?? [] where binding.kind == .connector && approved.contains(binding.id) {
            guard binding.area == scope.areaID, binding.enabled, componentsAllowed(binding), bindingInTime(binding.id),
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == chat.projectID }),
                  model.kind.isLocal || binding.eligible,
                  components.settings[binding.id]?["connection"]?.uuid.map(accountState) ?? .active == .active
            else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        }
        if let interval = selection.reviewedInterval {
            guard selection.validIntervalPicks, interval.chat == chat.id,
                  interval.route == ChatModelRoute(model, in: app), interval.start(in: chat) != nil
            else { throw Abort(.conflict, reason: "Review this conversation range again.") }
        }
        if let sources = selection.workspaceSources {
            guard selection.reviewedInterval != nil ||
                    ((1...8).contains(sources.count) && sources.allSatisfy({ $0.intervalOnly == nil })), Set(sources).count == sources.count,
                  selection.analysisDocuments == nil, selection.canvasSummary == nil,
                  selection.canvasRevision == nil, selection.record == nil,
                  sources.allSatisfy({ model.kind.isLocal || !$0.localOnly }) else {
                throw Abort(.forbidden, reason: "Review the selected workspace sources and model.")
            }
            for source in sources {
                do {
                    if selection.reviewedInterval != nil {
                        // The interval grant is checked against this device's
                        // current-chat view when the request is frozen.
                        try WorkspaceSourceAuth(self).verify(source)
                        try validateWorkspaceOwner(source)
                    } else if let device {
                        try validateWorkspaceSource(source, in: chat.id, device: device)
                    } else {
                        try validateWorkspaceSource(source)
                    }
                }
                catch { throw Abort(.conflict, reason: "Workspace source changed. Search again.") }
            }
        }
        if let id = selection.reference {
            guard model.kind.isLocal, let device,
                  MemoryWorkspaceAdapter.canReference(id, currentChat: chat.id, device: device, in: self) else {
                throw Abort(.forbidden, reason: "Choose an available message and a local model.")
            }
        }
    }
}

/// Resolve exactly the source attached to a persisted citation. Revocation of
/// one citation must not authorize another, or invalidate unrelated evidence.
enum CitationTarget {
    case workspace(WorkspaceSource, OptionsRequest)
    case text(String)
    case document(TurnCatalog.Resource, SourceLocation)
    case method(TurnCatalog.Skill, String?, Bool)
}

extension ServerState {
    func citation(_ task: UUID, key: String) throws -> CitationTarget {
        let invalid = StorageError("This source is no longer available.")
        guard let matches = context.traces[task]?.sources.filter({ $0.id == key }),
              matches.count == 1, let source = matches.first,
              let pin = context.requests[task], pin.taskID == task,
              let work = runs.first(where: { $0.id == task && $0.status == .completed }),
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              let index = chat.messages.firstIndex(where: { $0.id == pin.origin }),
              let provider = pin.basis?.target.provider ?? app.models.first(where: { $0.id == pin.modelID })?.kind,
              pin.accepts(try resolve(chat)) else { throw invalid }
        try requirePairedDevice(pin.deviceID)
        // A failed inline pin must not remain accessible through the trace
        // or source endpoints. Unpinned legacy references still resolve.
        if let blocks = chat.messages.first(where: { $0.id == task && $0.role == .assistant })?.presentation?.blocks,
           blocks.contains(where: { $0.id.hasPrefix("src1:\(key):") }) {
            guard source.kind == .reference, matchesReplyPin(pin, citation: source) else { throw invalid }
        }
        let location = source.location
        if let locator = location.workspaceSource {
            guard source.kind == .reference, location == locator.location else { throw invalid }
            try validateWorkspaceSource(locator, for: pin)
            return .workspace(locator, OptionsRequest(chat))
        }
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
            if location.position == "task" || location.position.hasPrefix("task/") {
                guard let checked = history.taskSource(location) else { throw invalid }
                return .text(checked.message.text)
            }
            guard let message = (history.earlier + history.recent).first(where: { $0.id == location.id }) else { throw invalid }
            if !location.position.isEmpty {
                guard HistoryExcerpt(restoring: message, version: history.version(of: message), at: location) != nil else {
                    throw invalid
                }
            }
            return .text(message.text)
        default: throw invalid
        }
    }
}

func registerTurnRoutes(_ api: RoutesBuilder, service: AidesService) {
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
    api.post("context", "search") { request in
        let device = try await service.authenticatedDevice(request)
        try checkWorkspaceFields(request, allowed: ["workspace", "draft", "query", "area", "kind", "cursor", "limit"])
        let search = try decode(WorkspaceSearchRequest.self, request)
        let page = try await gateway.searchWorkspace(search, caller: .page(device: device, draft: search.draft),
            in: await service.store.snapshot(), host: service.host, store: service.store)
        _ = try await service.authenticatedDevice(request)
        return try json(page)
    }
    api.post("context", "options") { request in
        let device = try await service.authenticatedDevice(request)
        let draft = try decode(OptionsRequest.self, request)
        let state = await service.store.snapshot()
        let catalog = try gateway.options(draft, device: device, in: state)
        let issues = state.unavailableAccountTools(in: catalog.scope)
        let widgets = state.analysisWidgetOptions(in: catalog.scope, locale: draft.locale)
        var options = ContextOptions(revision: catalog.scope.revision, items: catalog.options(),
                                       unavailableAccounts: issues.isEmpty ? nil : issues,
                                       supportsDocumentAnalysis: true,
                                       supportsWorkspaceSearch: state.workspaceSourceKey?.count == 32,
                                       supportsReportCanvas: ChatProjection.available,
                                       analysisWidgets: widgets,
                                       analysisWorkerLimit: AnalysisWorkerProgress.supportedCounts.upperBound,
                                       supportsSelectedOnly: true, supportsMessageOnly: true)
        if options.supportsWorkspaceSearch == true, ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" {
            options.areaChangeVersion = 1
        }
        options.supportsReviewedInterval = options.supportsWorkspaceSearch
        if SubagentGrant.available {
            options.subagentVersion = SubagentGrant.version
            options.sharedSubagentVersion = 2
            options.comparisonVersion = ComparisonDelivery.reviewVersion
            options.supportsSeparateChecks = true
        }
        options.agentTools = state.agentToolOffer(for: device)
        options.agentTerminalVersion = options.agentTools == nil ? nil : 2
        options.chatBrowse = options.agentTools
        options.supportsShortInterval = options.supportsReviewedInterval
        options.supportsConfirmedStart = options.supportsReviewedInterval
        if draft.reviewInterval != nil {
            options.intervalSources = try state.reviewInterval(draft, device: device)
        }
        return try json(options)
    }
    api.post("context", "preview", ":id", ":revision") { request in
        let device = try await service.authenticatedDevice(request)
        let key = try id(request)
        let fields = try checkWorkspaceFields(request, allowed: ["id", "area", "project", "source", "draft"])
        if fields.contains("source") || fields.contains("draft") {
            guard fields == ["source", "draft"] else { throw Abort(.badRequest) }
            let input = try decode(WorkspacePreviewRequest.self, request)
            guard key == input.source.id, request.parameters.get("revision") == String(input.source.version)
            else { throw Abort(.conflict, reason: "Workspace source changed. Search again.") }
            do {
                let text = try await gateway.readWorkspace(input.source, caller: .page(device: device, draft: input.draft),
                    in: await service.store.snapshot(), host: service.host, store: service.store)
                _ = try await service.authenticatedDevice(request)
                return try json(ContextEvidence(text))
            } catch {
                _ = try await service.authenticatedDevice(request)
                throw Abort(.conflict, reason: "This source is no longer available. Search again.")
            }
        }
        let draft = try decode(OptionsRequest.self, request)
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
            let state = await service.store.snapshot()
            let text: String
            if let ref = state.context.traces[task]?.sources.first(where: { $0.id == key })?.location.workspaceSource {
                guard case let .workspace(source, draft) = try gateway.resolveCitation(task, key: key, device: device, in: state),
                      ref == source else { throw Abort(.notFound) }
                let original = try await gateway.readWorkspace(source, caller: .page(device: device, draft: draft),
                    in: state, host: service.host, store: service.store)
                text = try state.receivedWorkspaceText(task: task, key: key, original: original)
            } else {
                text = try gateway.citation(task, key: key, device: device, in: state)
            }
            let latest = await service.store.snapshot()
            _ = try gateway.resolveCitation(task, key: key, device: device, in: latest)
            guard let issued = state.context.traces[task]?.sources.first(where: { $0.id == key }),
                  let current = latest.context.traces[task]?.sources.first(where: { $0.id == key }),
                  issued.location == current.location, issued.label.utf8.elementsEqual(current.label.utf8)
            else { throw Abort(.notFound) }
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
        let task = try id(request)
        let state = await service.store.snapshot()
        let trace = try gateway.trace(task, device: device, in: state)
        if request.query[String.self, at: "display"] == "citation" {
            return try json(state.citationTrace(trace, task: task, device: device))
        }
        return try json(trace)
    }
}
