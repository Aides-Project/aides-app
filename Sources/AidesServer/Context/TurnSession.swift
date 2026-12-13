import AidesCore
import AidesExecution
import Foundation

enum LookupFailure: Error { case invalidResponse }

/// A value owned by one attempt. No handles are saved, returned to clients, or accepted in chat text.
struct TurnSession: Sendable {
    let request: ContextRequest
    let catalog: TurnCatalog
    let base: ModelContext
    let local: Bool
    let history: ChatHistory
    var items: [ContextItem] = []
    var omissions = [String]()
    private var loaded = Set<UUID>()
    private var documents: DocumentSource
    private var displayed = Set<SourceUse>()
    private(set) var consulted = Set<SourceUse>()
    private var provenance = [SourceLocation: SourceUse]()
    private var supplements = [String: (TurnCatalog.Skill, String)]()
    private var handles = [String: Passage]()
    private var historyHandles = [String: Message]()
    private var operations = Set<Data>()
    private var results = [String]()
    private var directory = [String]()
    private var issued = Set<String>()
    private var reads = 0
    private(set) var calls = 0
    let deadline = ContinuousClock.now + .seconds(35)
    private var selection: TurnSelection? { request.selection }
    private var question: String { base.currentMessage.text }

    init(_ request: ContextRequest, latest: @Sendable () async -> ServerState, work: WorkItem, model: ModelProfile,
         registry: ComponentRegistry, base: ModelContext, reader: (any DocumentReading)? = nil) async throws {
        let state = await latest()
        self.request = request
        self.base = base
        local = model.kind.isLocal
        let discover = (local || request.selection?.lookup == true) && (request.lookupCount ?? 0) < 3 &&
            !Self.isGreeting(base.currentMessage.text)
        let access = try TurnAccess(request, state: state, registry: registry, local: local, discover: discover)
        catalog = access.catalog
        documents = DocumentSource(reader: reader ?? registry)
        guard let history = access.history, request.taskID == work.id else { throw StorageError("Missing message.") }
        self.history = history
        if catalog.excludedRequirements { omissions.append("Some standing requirements were not approved.") }
        let recent = Set(base.history.compactMap(\.sourceMessageID))
        let clues = ([question] + base.attachments.compactMap { $0.text.map { String($0.prefix(1000)) } }
            + base.history.suffix(2).map { String($0.text.prefix(300)) }).joined(separator: " ")
        items = try NoteSource(notes: catalog.notes, question: clues, cutoff: request.cutoff,
                               excluded: recent).items(in: request.scope, purpose: .reply, budget: 4096)
        let used = Set(items.compactMap { state.context.notes[$0.source.id]?.source })
        for message in history.search(question) where !used.contains(message.id) && message.id != selection?.reference {
            addHistory(message, full: false)
        }
        for turn in access.summaries.values.sorted(by: { $0.revision > $1.revision })
            .filter({ !used.contains($0.user) && $0.user != selection?.reference }).prefix(3) {
            add(.history, .init(turn.user), "Earlier user goal", turn.excerpt,
                use: .summary(turn.reply, turn.revision))
        }
        if let message = access.reference, !recent.contains(message.id) {
            add(.reference, .init(message.id), "Selected message · " + message.role.rawValue, message.text,
                use: .selectedMessage(message.id), required: true)
        }
        if let id = selection?.skill, let skill = catalog.skills.first(where: { $0.binding.id == id }) {
            let current = try TurnAccess(request, state: await latest(), registry: registry, local: local,
                                         validating: [skill.use(.entry)])
            try load(current.catalog.skill(id, version: skill.binding.version), required: true)
        }
        for doc in catalog.resources where selection?.documents.contains(doc.document.id) == true {
            let current = try TurnAccess(request, state: await latest(), registry: registry, local: local,
                                         validating: [doc.use(.full)])
            let active = try current.catalog.resource(doc.document.id, version: doc.document.version)
            guard let parts = try documents.parts(active, required: true) else {
                throw StorageError("The selected document is unavailable. Import it again.")
            }
            for part in parts { addPassage(part, required: true) }
        }
        if let last = access.priorAttachment, base.attachments.isEmpty,
           question.range(of: "附件|稿子|attach|previous file", options: [.regularExpression, .caseInsensitive]) != nil {
            omissions.append("Previous attachments expired. Attach them again.")
            if local {
                add(.progress, .init(last), "Attachment status", "Previous files unavailable. Ask to attach again.",
                    use: .attachmentStatus(last))
            }
        }
        if needsLookup {
            // Leave room for a full batch of directed lookups after bounded automatic recall.
            for resource in catalog.resources.prefix(8) where reads < 3 && rank(resource.document.name) > 0 {
                guard .now < deadline else { break }
                let current = try TurnAccess(request, state: await latest(), registry: registry, local: local,
                                             validating: [resource.use(.excerpt)])
                let active = try current.catalog.resource(resource.document.id, version: resource.document.version)
                reads += 1
                try search(question, resource: active, preview: true)
            }
            let methods = catalog.skills.filter { !$0.binding.manual && !loaded.contains($0.binding.id) }
            for skill in methods.sorted(by: { rank($0.entry.searchable) > rank($1.entry.searchable) }).prefix(methods.count > 12 ? 6 : 12) {
                expose(skill)
            }
            for doc in catalog.resources.sorted(by: { rank($0.document.name) > rank($1.document.name) }).prefix(12) {
                expose(doc)
            }
        }
    }

    private static func isGreeting(_ text: String) -> Bool {
        let short = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return ["hi", "hello", "hey", "你好", "嗨", "谢谢", "thanks", "thank you"].contains(short)
    }

    var needsLookup: Bool {
        guard local || selection?.lookup == true, calls + (request.lookupCount ?? 0) < 3, reads < 6, .now < deadline else { return false }
        let hasSources = !supplements.isEmpty || !catalog.resources.isEmpty || catalog.skills.contains { !$0.binding.manual && !loaded.contains($0.binding.id) }
        let recalls = question.range(of: "上次|之前|回顾|earlier|last time|previous|recall|remember", options: [.regularExpression, .caseInsensitive]) != nil
        let short = question.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !Self.isGreeting(question) else { return false }
        if base.attachments.isEmpty && short.range(of: "^(只检查|仅限|限于|只看|only (check|consider)|scope:|limit to)\\s*[a-z0-9 ._-]+$",
            options: .regularExpression) != nil { return false }
        let asks = question.range(of: "核对|查阅|对照|规范|参考|检索|根据|要求|标准|review|compare|check|verify|according to|look up|[?？]",
                                  options: [.regularExpression, .caseInsensitive]) != nil
        let relevant = catalog.resources.contains { rank($0.document.name) > 0 }
            || catalog.skills.contains { !$0.binding.manual && rank($0.entry.searchable) > 0 }
        return (hasSources && (recalls || asks || relevant || !base.attachments.isEmpty))
            || (recalls && (!history.earlier.isEmpty || !catalog.notes.isEmpty))
    }

    private func rank(_ text: String) -> Int { ContextBuilder.score(question, in: text) }

    private mutating func expose(_ skill: TurnCatalog.Skill) {
        if issued.insert(skill.handle).inserted {
            displayed.insert(skill.use(.directory))
            directory.append(skill.handle + " " + String(skill.entry.searchable.prefix(240)))
        }
    }

    private mutating func expose(_ resource: TurnCatalog.Resource) {
        if issued.insert(resource.handle).inserted {
            displayed.insert(resource.use(.directory))
            directory.append(resource.handle + " " + resource.document.name)
        }
    }

    func dependency(of item: ContextItem) throws -> SourceUse {
        switch item.kind {
        case .instruction, .memory: return .note(item.source.id, item.source.version)
        default:
            guard let use = provenance[item.source] else { throw StorageError("Missing evidence identity.") }
            return use
        }
    }

    mutating func planningItems() throws -> [ContextItem] {
        guard needsLookup else { throw StorageError("Lookup is unavailable or exhausted.") }
        calls += 1
        var ops = [String]()
        if catalog.skills.contains(where: { !$0.binding.manual }) { ops += ["search_skills(query)", "load_skill(handle)"] }
        if !catalog.resources.isEmpty {
            ops += ["list_resources(query)", "search_resources(handle,query)", "read_resource(hit handle)"]
            if catalog.resources.contains(where: { $0.supportsRecords && issued.contains($0.handle) }) {
                ops += ["query_records(handle,filter:{operation:rows/count/sum/group,field,equals?})"]
            }
        }
        if !supplements.isEmpty { ops.append("read_resource(supplement handle)") }
        if !history.earlier.isEmpty {
            ops += ["search_history(query)", "read_history(handle)"]
            displayed.insert(.historyAvailable)
        }
        if catalog.notes.contains(where: { $0.type != .instruction }) {
            ops.append("search_memory(query)")
            displayed.insert(.memoryAvailable)
        }
        var evidence = [String]()
        for item in items.filter({ ($0.kind == .reference || $0.kind == .skill) && $0.source.id != selection?.reference }).prefix(6) {
            displayed.insert(try dependency(of: item))
            evidence.append(item.label + " " + String(item.text.prefix(100)))
        }
        consulted.formUnion(displayed)
        let status = (ops + directory + results + evidence).joined(separator: "\n")
        return [.init(kind: .progress, source: .init(request.taskID), scope: .chat(request.scope.chatID),
                      label: "Lookup \(calls)/3 · read-only catalog", text: status, required: true, localOnly: local)]
    }

    private mutating func add(_ kind: ContextKind, _ source: SourceLocation, _ label: String, _ text: String,
                              use: SourceUse, required: Bool = false, score: Int = 1) {
        if let i = items.firstIndex(where: { $0.source == source && $0.kind == kind }) {
            guard !items[i].required, required || text.count > items[i].text.count else { return }
            items.remove(at: i)
        }
        provenance[source] = use
        items.append(.init(kind: kind, source: source, scope: .chat(request.scope.chatID), label: label,
                           text: text, required: required, score: score, localOnly: local))
    }

    private mutating func load(_ skill: TurnCatalog.Skill, required: Bool) throws {
        guard !loaded.contains(skill.binding.id) else { return }
        let text: String
        do { text = try skill.read(using: catalog.registry, local: local) }
        catch is CancellationError { throw CancellationError() }
        catch {
            guard !required else { throw StorageError("The selected skill is unavailable. Reinstall it.") }
            omissions.append("An optional skill was unreadable.")
            return
        }
        loaded.insert(skill.binding.id)
        if local {
            for name in skill.supplementNames {
                let key = "a" + String(supplements.count + 1)
                supplements[key] = (skill, name)
                directory.append(key + " supplement · " + name)
                displayed.insert(skill.use(.entry))
            }
        }
        add(.skill, .init(skill.binding.id, version: skill.binding.version), skill.entry.name,
            text, use: skill.use(.entry), required: required, score: 50)
    }

    private mutating func search(_ query: String, resource: TurnCatalog.Resource, preview: Bool) throws {
        guard let search = try documents.search(query, in: resource, limit: preview ? 2 : 8) else {
            omissions.append("An optional document was unreadable.")
            return
        }
        if search.degraded { omissions.append("Search used a limited fallback.") }
        for hit in search.hits {
            if !preview {
                guard !handles.values.contains(hit) else { continue }
                let key = "p\(handles.count + 1)"
                handles[key] = hit
                displayed.insert(resource.use(.excerpt))
                results.append(key + " " + hit.location.position + " " + String(hit.text.prefix(100)))
            }
            addPassage(hit)
        }
    }

    private mutating func addPassage(_ part: Passage, required: Bool = false) {
        add(.reference, part.location, part.name + " · " + part.location.position, part.text,
            use: .document(part.location.id, part.location.version, required ? .full : .excerpt),
            required: required, score: 5 + rank(part.searchable))
    }

    private mutating func addHistory(_ message: Message, full: Bool) {
        add(.history, .init(message.id), "Earlier " + message.role.rawValue,
            String(message.text.prefix(full ? 4000 : 350)), use: .message(message), score: 3)
    }

    private func currentAccess(_ state: ServerState) throws -> TurnAccess {
        guard calls > 0, local || selection?.lookup == true else { throw StorageError("Lookup is not authorized.") }
        let access = try TurnAccess(request, state: state, registry: catalog.registry, local: local)
        try access.validate(consulted, verifyFiles: false)
        return access
    }

    mutating func consume(_ output: String, latest: @Sendable () async -> ServerState) async throws -> Bool {
        let access = try currentAccess(await latest())
        let batch: [Lookup]
        do { batch = try Lookup.parse(output) }
        catch { throw LookupFailure.invalidResponse }
        var updated = self
        let changed = try await updated.runBatch(batch, first: access, latest: latest)
        self = updated
        return changed
    }

    private mutating func runBatch(_ batch: [Lookup], first: TurnAccess, latest: () async -> ServerState) async throws -> Bool {
        guard !batch.isEmpty, reads + batch.count <= 6, calls <= 3, .now < deadline else { return false }
        let before = items.count + directory.count + handles.count + historyHandles.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for (index, op) in batch.enumerated() {
            try Task.checkCancellation()
            guard .now < deadline else { break }
            guard operations.insert(try encoder.encode(op)).inserted else { continue }
            reads += 1
            let handle = op.handle ?? ""
            let query = op.query ?? ""
            let invalid = StorageError("Unknown or expired lookup handle.")
            // A preceding PDF read may have allowed a second client to revoke a binding.
            let access = index == 0 ? first : try currentAccess(await latest())
            let current = access.catalog
            switch op.op {
            case .search_skills:
                for skill in catalog.skills.filter({ !$0.binding.manual && ContextBuilder.score(query, in: $0.entry.searchable) > 0 }).prefix(6) {
                    guard current.skills.contains(where: { $0.binding.id == skill.binding.id }) else { continue }
                    expose(skill)
                }
            case .load_skill:
                guard issued.contains(handle), let skill = catalog.skills.first(where: { $0.handle == handle && !$0.binding.manual }) else { throw invalid }
                let active = try current.skill(skill.binding.id, version: skill.binding.version)
                try load(active, required: false)
            case .list_resources:
                for doc in catalog.resources.filter({ query.isEmpty || ContextBuilder.score(query, in: $0.document.name) > 0 }).prefix(8) {
                    guard current.resources.contains(where: { $0.document.id == doc.document.id }) else { continue }
                    expose(doc)
                }
            case .search_resources, .query_records:
                guard issued.contains(handle), let doc = catalog.resources.first(where: { $0.handle == handle }) else { throw invalid }
                let active = try current.resource(doc.document.id, version: doc.document.version)
                if let filter = op.filter {
                    let result = try documents.records(filter, in: active)
                    add(.reference, result.location, result.name, result.text, use: active.use(.excerpt))
                } else {
                    try search(query, resource: active, preview: false)
                }
            case .read_resource:
                if let (method, name) = supplements[handle] {
                    let active = try current.skill(method.binding.id, version: method.binding.version)
                    let text = try active.read(using: current.registry, supplement: name, local: local)
                    add(.reference, .init(active.binding.id, version: active.binding.version, position: name),
                        active.entry.name + " · " + name, text, use: active.use(.supplement(name)))
                } else {
                    guard let hit = handles[handle] else { throw invalid }
                    let active = try current.resource(hit.location.id, version: hit.location.version)
                    guard try documents.parts(active, required: true)?.contains(hit) == true else { throw invalid }
                    addPassage(hit)
                }
            case .search_history:
                for message in access.history?.search(query) ?? [] where message.id != selection?.reference {
                    if historyHandles.values.contains(where: { $0.id == message.id }) { continue }
                    let key = "h\(historyHandles.count + 1)"
                    historyHandles[key] = message
                    displayed.insert(.message(message))
                    results.append(key + " " + String(message.text.prefix(100)))
                    addHistory(message, full: false)
                }
            case .read_history:
                guard let message = historyHandles[handle] else { throw invalid }
                try access.validate([.message(message)], verifyFiles: false)
                addHistory(message, full: true)
            case .search_memory:
                items += try NoteSource(notes: current.notes.filter { $0.type != .instruction }, question: query,
                    cutoff: request.cutoff, excluded: []).items(in: request.scope, purpose: .reply, budget: 2048).prefix(8)
            }
            results.append(op.op.rawValue + " completed")
        }
        let changed = items.count + directory.count + handles.count + historyHandles.count > before
        if !changed && !results.isEmpty && handles.isEmpty && historyHandles.isEmpty && loaded.isEmpty {
            omissions.append("No matching evidence found.")
        }
        return changed
    }

    mutating func fallback(latest: @Sendable () async -> ServerState) async throws {
        let current = try currentAccess(await latest()).catalog
        omissions.append("Lookup incomplete. Used available evidence.")
        guard .now < deadline, reads < 6 else { return }
        if let method = current.skills.first(where: { !$0.binding.manual && rank($0.entry.searchable) > 0 }) {
            reads += 1
            try load(method, required: false)
        }
        for resource in current.resources.prefix(8) where reads < 6 && rank(resource.document.name) > 0 {
            guard .now < deadline else { break }
            let renewed = try currentAccess(await latest()).catalog
            let active = try renewed.resource(resource.document.id, version: resource.document.version)
            reads += 1
            try search(question, resource: active, preview: true)
        }
    }
}
