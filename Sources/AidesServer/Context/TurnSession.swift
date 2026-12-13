import AidesCore
import AidesExecution
import Foundation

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
    private var cache = [UUID: [Passage]]()
    private var supplements = [String: (TurnCatalog.Skill, String)]()
    private var handles = [String: Passage]()
    private var historyHandles = [String: Message]()
    private var operations = Set<Data>()
    private var results = [String]()
    private var directory = [String]()
    private var issued = Set<String>()
    private var reads = 0
    private(set) var calls = 0
    private let deadline = ContinuousClock.now + .seconds(35)
    private var selection: TurnSelection? { request.selection }
    private var question: String { base.currentMessage.text }

    init(_ request: ContextRequest, state: ServerState, work: WorkItem, model: ModelProfile,
         registry: ComponentRegistry, base: ModelContext) throws {
        self.request = request
        self.base = base
        local = model.kind.isLocal
        catalog = try TurnCatalog(state: state, scope: request.scope, registry: registry,
                                  selection: request.selection, local: model.kind.isLocal)
        guard let chat = state.app.chats.first(where: { $0.id == request.scope.chatID }),
              let index = chat.messages.firstIndex(where: { $0.id == request.origin }) else {
            throw StorageError("Missing message.")
        }
        history = ChatHistory(state, chat: chat, before: index, work: work, local: model.kind.isLocal)
        if catalog.excludedRequirements { omissions.append("Some standing requirements were not approved.") }
        let recent = Set(base.history.compactMap(\.sourceMessageID))
        let clues = ([question] + base.attachments.compactMap { $0.text.map { String($0.prefix(1000)) } }
            + base.history.suffix(2).map { String($0.text.prefix(300)) }).joined(separator: " ")
        items = try NoteSource(notes: catalog.notes, question: clues, cutoff: request.cutoff,
                               excluded: recent).items(in: request.scope, purpose: .reply, budget: 4096)
        let used = Set(items.compactMap { state.context.notes[$0.source.id]?.source })
        for message in history.search(question) where !used.contains(message.id) {
            addHistory(message, full: false)
        }
        if local {
            let old = Set(history.earlier.map(\.id))
            let summaries = state.context.summaries.values.filter {
                $0.chatID == request.scope.chatID && old.contains($0.user) && $0.revision <= request.cutoff &&
                !used.contains($0.user)
            }.sorted { $0.revision > $1.revision }
            for turn in summaries.prefix(3) {
                add(.history, .init(turn.user), "Earlier user goal", turn.excerpt)
            }
        }
        if let id = selection?.reference {
            guard local, let message = state.app.chats.lazy.flatMap(\.messages).first(where: { $0.id == id }),
                  state.context.traces[id]?.restricted != true else { throw StorageError("Reference unavailable.") }
            if !recent.contains(id) {
                add(.reference, .init(id), "Selected message · " + message.role.rawValue, message.text, required: true)
            }
        }
        if let id = selection?.skill, let skill = catalog.skills.first(where: { $0.binding.id == id }) {
            try load(skill, required: true)
        }
        for doc in catalog.resources where selection?.documents.contains(doc.document.id) == true {
            for part in try parts(doc) { addPassage(part, required: true) }
        }
        if let last = chat.messages[..<index].last(where: { $0.attachments?.isEmpty == false }),
           base.attachments.isEmpty, question.range(of: "附件|稿子|attach|previous file", options: [.regularExpression, .caseInsensitive]) != nil {
            omissions.append("Previous attachments expired. Attach them again.")
            if local { add(.progress, .init(last.id), "Attachment status", "Previous files unavailable. Ask to attach again.") }
        }
        if needsLookup {
            // Bounded recall can still supply evidence when a small model stops at "answer".
            for resource in catalog.resources.prefix(8) where rank(resource.document.name) > 0 {
                let search = LibrarySearch(question, in: try parts(resource), limit: 2, index: catalog.registry.indexURL(resource.document))
                for hit in search.hits { addPassage(hit) }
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

    var needsLookup: Bool {
        guard local || selection?.lookup == true, calls + (request.lookupCount ?? 0) < 3, reads < 6, .now < deadline else { return false }
        let hasSources = !supplements.isEmpty || !catalog.resources.isEmpty || catalog.skills.contains { !$0.binding.manual && !loaded.contains($0.binding.id) }
        let recalls = question.range(of: "上次|之前|回顾|earlier|last time|previous|recall|remember", options: [.regularExpression, .caseInsensitive]) != nil
        let short = question.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !["hi","hello","hey","你好","嗨","谢谢","thanks","thank you"].contains(short) else { return false }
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
            directory.append(skill.handle + " " + String(skill.entry.searchable.prefix(240)))
        }
    }

    private mutating func expose(_ resource: TurnCatalog.Resource) {
        if issued.insert(resource.handle).inserted { directory.append(resource.handle + " " + resource.document.name) }
    }

    mutating func planningItems() -> [ContextItem] {
        calls += 1
        var ops = [String]()
        if catalog.skills.contains(where: { !$0.binding.manual }) { ops += ["search_skills(query)", "load_skill(handle)"] }
        if !catalog.resources.isEmpty {
            ops += ["list_resources(query)", "search_resources(handle,query)", "read_resource(hit handle)"]
            if catalog.resources.contains(where: { $0.document.name.hasSuffix(".csv") }) {
                ops += ["query_records(handle,filter:{operation:rows/count/sum/group,field,equals?})"]
            }
        }
        if !supplements.isEmpty { ops.append("read_resource(supplement handle)") }
        if !history.earlier.isEmpty { ops += ["search_history(query)", "read_history(handle)"] }
        if !catalog.notes.isEmpty { ops.append("search_memory(query)") }
        let evidence = items.filter { ($0.kind == .reference || $0.kind == .skill) && $0.source.id != selection?.reference }.prefix(6)
            .map { $0.label + " " + String($0.text.prefix(100)) }
        let status = (ops + directory + results + evidence).joined(separator: "\n")
        return [.init(kind: .progress, source: .init(request.taskID), scope: .chat(request.scope.chatID),
                      label: "Lookup \(calls)/3 · read-only catalog", text: status, required: true, localOnly: local)]
    }

    private mutating func add(_ kind: ContextKind, _ source: SourceLocation, _ label: String, _ text: String,
                              required: Bool = false, score: Int = 1) {
        if let i = items.firstIndex(where: { $0.source == source && $0.kind == kind }) {
            if required || text.count > items[i].text.count { items.remove(at: i) } else { return }
        }
        items.append(.init(kind: kind, source: source, scope: .chat(request.scope.chatID), label: label,
                           text: text, required: required, score: score, localOnly: local))
    }

    private mutating func load(_ skill: TurnCatalog.Skill, required: Bool) throws {
        guard !loaded.contains(skill.binding.id) else { return }
        let data = try catalog.registry.read(skill.package, path: skill.entry.entry)
        guard data.count <= 32_768 else { throw StorageError("Skill exceeds the reading limit.") }
        loaded.insert(skill.binding.id)
        // The approved cloud preview covers SKILL.md only. Supplements stay local.
        if local {
            let prefix = "skills/" + skill.entry.id + "/references/"
            for path in skill.package.hashes.keys.sorted().filter({ $0.hasPrefix(prefix) && $0.hasSuffix(".md") }).prefix(6) {
                let key = "a" + String(supplements.count + 1)
                supplements[key] = (skill, path)
                directory.append(key + " supplement · " + (path as NSString).lastPathComponent)
            }
        }
        add(.skill, .init(skill.binding.id, version: skill.binding.version), skill.entry.name,
            String(decoding: data, as: UTF8.self), required: required, score: 50)
    }

    private mutating func parts(_ resource: TurnCatalog.Resource) throws -> [Passage] {
        if let known = cache[resource.document.id] { return known }
        let parts = try catalog.registry.passages(resource.document)
        cache[resource.document.id] = parts
        return parts
    }

    private mutating func addPassage(_ part: Passage, required: Bool = false) {
        add(.reference, part.location, part.name + " · " + part.location.position, part.text,
            required: required, score: 5 + rank(part.searchable))
    }

    private mutating func addHistory(_ message: Message, full: Bool) {
        add(.history, .init(message.id), "Earlier " + message.role.rawValue,
            String(message.text.prefix(full ? 4000 : 350)), score: 3)
    }

    mutating func consume(_ output: String) throws -> Bool {
        var updated = self
        let changed = try updated.runBatch(Lookup.parse(output))
        self = updated
        return changed
    }

    private mutating func runBatch(_ batch: [Lookup]) throws -> Bool {
        guard !batch.isEmpty, reads + batch.count <= 6, calls <= 3, .now < deadline else { return false }
        let before = items.count + directory.count + handles.count + historyHandles.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for op in batch {
            try Task.checkCancellation()
            guard operations.insert(try encoder.encode(op)).inserted else { continue }
            reads += 1
            let handle = op.handle ?? ""
            let query = op.query ?? ""
            let invalid = StorageError("Unknown or expired lookup handle.")
            switch op.op {
            case .search_skills:
                for skill in catalog.skills.filter({ !$0.binding.manual && ContextBuilder.score(query, in: $0.entry.searchable) > 0 }).prefix(6) {
                    expose(skill)
                }
            case .load_skill:
                guard issued.contains(handle), let skill = catalog.skills.first(where: { $0.handle == handle && !$0.binding.manual }) else { throw invalid }
                try load(skill, required: false)
            case .list_resources:
                for doc in catalog.resources.filter({ query.isEmpty || ContextBuilder.score(query, in: $0.document.name) > 0 }).prefix(8) {
                    expose(doc)
                }
            case .search_resources, .query_records:
                guard issued.contains(handle), let doc = catalog.resources.first(where: { $0.handle == handle }) else { throw invalid }
                if let filter = op.filter {
                    guard doc.document.name.lowercased().hasSuffix(".csv") else { throw invalid }
                    let record = String(decoding: try catalog.registry.verified(doc.document), as: UTF8.self)
                    let value = try filter.apply(to: record)
                    guard value.utf8.count <= 8192 else { throw invalid }
                    add(.reference, .init(doc.document.id, version: doc.document.version, position: filter.operation.rawValue + " " + filter.field),
                        doc.document.name, value)
                } else {
                    let search = LibrarySearch(query, in: try parts(doc), index: catalog.registry.indexURL(doc.document))
                    if search.degraded { omissions.append("Search used a limited fallback.") }
                    for hit in search.hits {
                        if handles.values.contains(hit) { continue }
                        let h = "p\(handles.count + 1)"
                        handles[h] = hit
                        results.append(h + " " + hit.location.position + " " + String(hit.text.prefix(100)))
                        addPassage(hit)
                    }
                }
            case .read_resource:
                if let (method, path) = supplements[handle] {
                    let data = try catalog.registry.read(method.package, path: path)
                    guard data.count <= 16_384 else { throw invalid }
                    let name = (path as NSString).lastPathComponent
                    add(.reference, .init(method.binding.id, version: method.binding.version, position: name),
                        method.entry.name + " · " + name, String(decoding: data, as: UTF8.self))
                } else {
                    guard let hit = handles[handle] else { throw invalid }
                    addPassage(hit)
                }
            case .search_history:
                for message in history.search(query) {
                    if historyHandles.values.contains(where: { $0.id == message.id }) { continue }
                    let h = "h\(historyHandles.count + 1)"
                    historyHandles[h] = message
                    results.append(h + " " + String(message.text.prefix(100)))
                    addHistory(message, full: false)
                }
            case .read_history:
                guard let message = historyHandles[handle] else { throw invalid }
                addHistory(message, full: true)
            case .search_memory:
                items += try NoteSource(notes: catalog.notes.filter { $0.type != .instruction }, question: query,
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

    mutating func fallback() throws {
        omissions.append("Lookup incomplete. Used available evidence.")
        if let method = catalog.skills.first(where: { !$0.binding.manual && rank($0.entry.searchable) > 0 }) {
            try load(method, required: false)
        }
        for resource in catalog.resources.prefix(8) {
            let matches = LibrarySearch(question, in: try parts(resource), index: catalog.registry.indexURL(resource.document))
            for hit in matches.hits { addPassage(hit) }
        }
    }
}
