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
    private typealias Point = VerifiedEvidence.Point
    private typealias Read = VerifiedEvidence.Read
    private var checked = [Read]()
    private var advertised = Set<String>()
    private let suffix: String
    private var results = [String]()
    private var directory = [String]()
    private var issued = Set<String>()
    private(set) var reads = 0
    private(set) var calls = 0
    let deadline: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    private var selection: TurnSelection? { request.selection }
    private var question: String { base.currentMessage.text }

    init(_ request: ContextRequest, latest: @Sendable () async -> ServerState, work: Run, model: ModelProfile,
         registry: ComponentRegistry, base: ModelContext, reader: (any DocumentReading)? = nil,
         recovering: Bool = false, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) async throws {
        self.now = now
        self.deadline = now() + LookupLimits.attemptDuration
        let resuming = recovering || (request.lookupCount ?? 0) > 0
        suffix = resuming ? "-" + String((request.attemptID ?? UUID()).uuidString.prefix(8)) : ""
        let state = await latest()
        self.request = request
        self.base = base
        local = model.kind.isLocal
        let discover = recovering || ((local || request.selection?.lookup == true) &&
            LookupLimits.permitsCall(after: request.lookupCount ?? 0) && !Self.isGreeting(base.currentMessage.text))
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
        if needsLookup && !recovering {
            // Leave room for a full batch of directed lookups after bounded automatic recall.
            for resource in catalog.resources.prefix(8)
                where reads < LookupLimits.prefetchReads && rank(resource.document.name) > 0 {
                guard now() < deadline else { break }
                let current = try currentAccess(await latest(), verifyFiles: true)
                let active = try current.catalog.resource(resource.document.id, version: resource.document.version)
                try prefetch(active)
            }
        }
        if needsLookup {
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
        guard local || selection?.lookup == true, LookupLimits.permitsCall(after: calls + (request.lookupCount ?? 0)),
              LookupLimits.permitsRead(after: reads), now() < deadline else { return false }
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
            directory.append(skill.handle + suffix + " " + String(skill.entry.searchable.prefix(240)))
        }
    }

    private mutating func expose(_ resource: TurnCatalog.Resource) {
        if issued.insert(resource.handle).inserted {
            displayed.insert(resource.use(.directory))
            directory.append(resource.handle + suffix + " " + resource.document.name)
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
        advertised = Set(issued.map { $0 + suffix })
        advertised.formUnion(supplements.keys)
        advertised.formUnion(historyHandles.keys)
        advertised.formUnion(handles.keys)
        var lines = ops + directory + results + evidence
        for read in checked where !read.automatic {
            let name = display(read)
            lines.append(read.operation.rawValue + (name.isEmpty ? "" : " " + name) + ": " + read.outcome.rawValue)
        }
        if !gaps.isEmpty {
            lines.append("Missing evidence: " + gaps.values.map { display($0).isEmpty ? $0.operation.rawValue : display($0) }.sorted().joined(separator: ", "))
            lines.append("Try a different search or read a relevant hit. A directory alone is not evidence.")
        }
        let status = lines.joined(separator: "\n")
        return [.init(kind: .progress, source: .init(request.taskID), scope: .chat(request.scope.chatID),
                      label: "Lookup \(calls)/\(LookupLimits.callsPerRun) · read-only catalog",
                      text: status, required: true, localOnly: local)]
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
                let key = "a" + String(supplements.count + 1) + suffix
                supplements[key] = (skill, name)
                directory.append(key + " supplement · " + name)
                displayed.insert(skill.use(.entry))
            }
        }
        add(.skill, .init(skill.binding.id, version: skill.binding.version), skill.entry.name,
            text, use: skill.use(.entry), required: required, score: 50)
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

    private func currentAccess(_ state: ServerState, verifyFiles: Bool = false) throws -> TurnAccess {
        guard local || selection?.lookup == true else { throw StorageError("Lookup is not authorized.") }
        let access = try TurnAccess(request, state: state, registry: catalog.registry, local: local)
        try access.validate(consulted, verifyFiles: verifyFiles)
        return access
    }

    private func display(_ read: Read) -> String {
        guard let target = read.target else { return "" }
        if let doc = catalog.resources.first(where: { $0.document.id == target.id }) { return doc.handle + suffix }
        if let skill = catalog.skills.first(where: { $0.binding.id == target.id }) { return skill.handle + suffix }
        return historyHandles.first(where: { $0.value.id == target.id })?.key ?? ""
    }

    /// The checklist tracks the most recent observation for each requested source.
    /// Searching a different document cannot resolve an outstanding gap.
    private var gaps: [String: Read] {
        var missing = [String: Read]()
        for read in checked where !read.automatic {
            let key = read.target?.id.uuidString ?? read.operation.rawValue
            switch read.outcome {
            case .noMatch, .partial, .unavailable: missing[key] = read
            case .hit, .expanded: missing[key] = nil
            case .directoryOnly: break
            }
        }
        return missing
    }

    var verifiedIDs: Set<UUID> {
        var sources = Set(selection?.documents ?? [])
        if let id = selection?.reference { sources.insert(id) }
        for read in checked where read.operation != .load_skill && read.outcome != .directoryOnly {
            sources.formUnion(read.points.map { $0.location.id })
        }
        return sources
    }

    var verifiedCount: Int { verifiedIDs.count }

    var missingCount: Int {
        max(gaps.count, (calls > 0 || !checked.isEmpty || !consulted.isEmpty) && verifiedCount == 0 ? 1 : 0)
    }

    private func resolve(_ op: Lookup) throws -> SourceLocation? {
        let handle = op.handle ?? ""
        let invalid = LookupFailure.invalidResponse
        if op.handle != nil && !advertised.contains(handle) { throw invalid }
        switch op.op {
        case .search_skills:
            guard catalog.skills.contains(where: { !$0.binding.manual }) else { throw invalid }
        case .list_resources:
            guard !catalog.resources.isEmpty else { throw invalid }
        case .search_memory:
            guard consulted.contains(.memoryAvailable) else { throw invalid }
        case .search_history:
            guard consulted.contains(.historyAvailable) else { throw invalid }
        case .load_skill:
            guard let skill = catalog.skills.first(where: { !$0.binding.manual && $0.handle + suffix == handle }) else { throw invalid }
            return .init(skill.binding.id, version: skill.binding.version)
        case .search_resources, .query_records:
            guard let doc = catalog.resources.first(where: { $0.handle + suffix == handle }),
                  op.filter == nil || doc.supportsRecords else { throw invalid }
            return .init(doc.document.id, version: doc.document.version)
        case .read_history:
            guard let message = historyHandles[handle] else { throw invalid }
            return .init(message.id)
        case .read_resource:
            if let (skill, name) = supplements[handle] {
                return .init(skill.binding.id, version: skill.binding.version, position: try TaskBasis.fingerprint(name))
            }
            guard let hit = handles[handle] else { throw invalid }
            return hit.location
        }
        return nil
    }

    private mutating func accept(_ hit: Passage) {
        if !handles.values.contains(hit) {
            let key = "p\(handles.count + 1)" + suffix
            handles[key] = hit
            results.append(key + " " + hit.location.position + " " + String(hit.text.prefix(100)))
        }
        addPassage(hit)
    }

    private mutating func accept(_ message: Message, full: Bool) -> Point {
        if !historyHandles.values.contains(where: { $0.id == message.id }) {
            let key = "h\(historyHandles.count + 1)" + suffix
            historyHandles[key] = message
            results.append(key + " " + String(message.text.prefix(100)))
        }
        consulted.insert(.message(message))
        addHistory(message, full: full)
        return Point(.init(message.id), String(message.text.prefix(full ? 4000 : 350)))
    }

    private mutating func accept(_ item: ContextItem) -> Point {
        if !items.contains(where: { $0.source == item.source && $0.kind == item.kind }) { items.append(item) }
        consulted.insert(.note(item.source.id, item.source.version))
        return Point(item.source, item.text)
    }

    private mutating func accept(_ skill: TurnCatalog.Skill, name: String, target: SourceLocation) throws -> Point {
        let text = try skill.read(using: catalog.registry, supplement: name, local: local)
        add(.reference, .init(skill.binding.id, version: skill.binding.version, position: name),
            skill.entry.name + " · " + name, text, use: skill.use(.supplement(name)))
        consulted.insert(skill.use(.supplement(name)))
        return Point(target, text)
    }

    private mutating func prefetch(_ active: TurnCatalog.Resource) throws {
        let op = Lookup(op: .search_resources, handle: nil, query: question, filter: nil)
        let target = SourceLocation(active.document.id, version: active.document.version)
        let key = try Read.key(op, target: target)
        guard now() < deadline, LookupLimits.permitsRead(after: reads),
              !checked.contains(where: { $0.fingerprint == key }) else { return }
        reads += 1
        let read = try search(op, active, target, key, automatic: true)
        checked.append(read)
    }

    private mutating func search(_ op: Lookup, _ resource: TurnCatalog.Resource, _ target: SourceLocation,
                                 _ key: String, automatic: Bool = false) throws -> Read {
        guard let result = try documents.search(op.query ?? "", in: resource, limit: automatic ? 2 : 8) else {
            omissions.append("An optional document was unreadable.")
            return Read(operation: op.op, target: target, fingerprint: key, outcome: .unavailable, points: [], automatic: automatic)
        }
        consulted.insert(resource.use(.excerpt))
        if result.degraded { omissions.append("Search used a limited fallback.") }
        for hit in result.hits { accept(hit) }
        let points = result.hits.map { Point($0.location, $0.text) }
        return Read(operation: op.op, target: target, fingerprint: key,
                    outcome: points.isEmpty ? .noMatch : result.degraded ? .partial : .hit,
                    points: points, automatic: automatic)
    }

    private mutating func perform(_ op: Lookup, target: SourceLocation?, key: String, access: TurnAccess) throws -> Read {
        let current = access.catalog
        let query = op.query ?? ""
        let handle = op.handle ?? ""
        var outcome: VerifiedEvidence.Outcome = .hit
        var points = [Point]()
        switch op.op {
        case .search_skills:
            let skills = catalog.skills.filter { !$0.binding.manual && ContextBuilder.score(query, in: $0.entry.searchable) > 0 }.prefix(6)
            for skill in skills {
                _ = try current.skill(skill.binding.id, version: skill.binding.version)
                expose(skill)
            }
            outcome = skills.isEmpty ? .noMatch : .directoryOnly
        case .list_resources:
            let docs = catalog.resources.filter { query.isEmpty || ContextBuilder.score(query, in: $0.document.name) > 0 }.prefix(8)
            for doc in docs {
                _ = try current.resource(doc.document.id, version: doc.document.version)
                expose(doc)
            }
            outcome = docs.isEmpty ? .noMatch : .directoryOnly
        case .load_skill:
            guard let target else { throw LookupFailure.invalidResponse }
            let active = try current.skill(target.id, version: target.version)
            try load(active, required: false)
            if let item = items.first(where: { $0.kind == .skill && $0.source == target }) {
                points = [Point(target, item.text)]
                consulted.insert(active.use(.entry))
            } else { outcome = .unavailable }
        case .search_resources:
            guard let target else { throw LookupFailure.invalidResponse }
            let doc = try current.resource(target.id, version: target.version)
            return try search(op, doc, target, key)
        case .query_records:
            guard let target, let filter = op.filter else { throw LookupFailure.invalidResponse }
            let doc = try current.resource(target.id, version: target.version)
            let result = try documents.records(filter, in: doc)
            consulted.insert(doc.use(.excerpt))
            if result.text.isEmpty { outcome = .noMatch }
            else {
                add(.reference, result.location, result.name, result.text, use: doc.use(.excerpt))
                points = [Point(result.location, result.text)]
            }
        case .read_resource:
            guard let target else { throw LookupFailure.invalidResponse }
            if let (_, name) = supplements[handle] {
                let active = try current.skill(target.id, version: target.version)
                points = [try accept(active, name: name, target: target)]
            } else {
                let active = try current.resource(target.id, version: target.version)
                guard let hit = handles[handle], try documents.parts(active, required: true)?.contains(hit) == true else {
                    throw StorageError("The selected evidence changed.")
                }
                consulted.insert(active.use(.excerpt))
                addPassage(hit)
                points = [Point(hit.location, hit.text)]
            }
        case .search_history:
            for message in access.history?.search(query) ?? [] where message.id != selection?.reference {
                points.append(accept(message, full: false))
            }
            if points.isEmpty { outcome = .noMatch }
        case .read_history:
            guard let message = historyHandles[handle] else { throw LookupFailure.invalidResponse }
            try access.validate([.message(message)], verifyFiles: false)
            let previous = items.first { $0.kind == .history && $0.source.id == message.id }
            let point = accept(message, full: true)
            if let previous, point.length > previous.text.count { outcome = .expanded }
            points = [point]
        case .search_memory:
            let notes = NoteSource(notes: current.notes.filter { $0.type != .instruction }, question: query,
                                   cutoff: request.cutoff, excluded: [])
            for item in try notes.items(in: request.scope, purpose: .reply, budget: 2048).prefix(8) {
                points.append(accept(item))
            }
            if points.isEmpty { outcome = .noMatch }
        }
        consulted.formUnion(displayed)
        return Read(operation: op.op, target: target, fingerprint: key, outcome: outcome, points: points)
    }

    enum LookupMode { case legacy, loop }

    mutating func consume(_ output: String, latest: @Sendable () async -> ServerState) async throws -> Bool {
        let observation = try await evaluate(output, latest: latest, mode: .legacy)
        return !observation.answer && !observation.duplicateOnly &&
            (observation.gained || checked.last?.outcome == .directoryOnly)
    }

    mutating func evaluate(_ output: String, latest: @Sendable () async -> ServerState,
                           mode: LookupMode = .loop) async throws -> BatchObservation {
        // Both modes may fall back on malformed output. Only legacy callers treat
        // an invalid handle in an otherwise valid batch as a hard error.
        let batch: [Lookup]
        do { batch = try Lookup.parse(output) } catch { throw LookupFailure.invalidResponse }
        do { return try await runBatch(batch, latest: latest) }
        catch is LookupFailure where mode == .legacy {
            throw StorageError("Unknown or expired lookup handle.")
        }
    }

    private mutating func runBatch(_ batch: [Lookup], latest: @Sendable () async -> ServerState) async throws -> BatchObservation {
        guard calls > 0, calls + (request.lookupCount ?? 0) <= LookupLimits.callsPerRun else {
            throw LookupFailure.invalidResponse
        }
        let access = try currentAccess(await latest())
        // No action may guess a handle created by an earlier action in this batch.
        let targets = try batch.map(resolve)
        var updated = self
        var gained = false
        var adjusted = false
        var duplicateOnly = !batch.isEmpty
        for (index, op) in batch.enumerated() {
            try Task.checkCancellation()
            let target = targets[index]
            let key = try Read.key(op, target: target)
            if updated.checked.contains(where: { $0.fingerprint == key }) { continue }
            duplicateOnly = false
            // The model can ask for more than the remaining slots. Keep an unresolved
            // check rather than silently claiming coverage for an unexecuted read.
            let incomplete = Read(operation: op.op, target: target, fingerprint: key, outcome: .partial, points: [])
            guard LookupLimits.permitsRead(after: updated.reads), now() < deadline else {
                updated.checked.append(incomplete)
                continue
            }
            let current = index == 0 ? access : try updated.currentAccess(await latest(), verifyFiles: true)
            guard now() < deadline else { updated.checked.append(incomplete); continue }
            updated.reads += 1
            var candidate = updated
            let read = try candidate.perform(op, target: target, key: key, access: current)
            try Task.checkCancellation()
            guard now() < deadline else {
                updated.checked.append(incomplete)
                continue
            }
            if gaps[target?.id.uuidString ?? op.op.rawValue] != nil { adjusted = true }
            let previous = Set(updated.checked.flatMap(\.points))
            if read.points.contains(where: { !previous.contains($0) }) { gained = true }
            candidate.checked.append(read)
            updated = candidate
        }
        self = updated
        return .init(answer: batch.isEmpty, duplicateOnly: duplicateOnly, gained: gained, adjusted: adjusted,
                     verified: verifiedCount, missing: missingCount)
    }

    mutating func fallback(latest: @Sendable () async -> ServerState) async throws {
        omissions.append("Lookup incomplete. Used available evidence.")
        guard calls > 0, now() < deadline, LookupLimits.permitsRead(after: reads) else { return }
        let current = try currentAccess(await latest(), verifyFiles: true).catalog
        if let method = current.skills.first(where: { !$0.binding.manual && !loaded.contains($0.binding.id) && rank($0.entry.searchable) > 0 }) {
            let target = SourceLocation(method.binding.id, version: method.binding.version)
            let op = Lookup(op: .load_skill, handle: nil, query: nil, filter: nil)
            let key = try Read.key(op, target: target)
            if !checked.contains(where: { $0.fingerprint == key }) {
                let fresh = try currentAccess(await latest())
                guard now() < deadline else { return }
                reads += 1
                let read = try perform(op, target: target, key: key, access: fresh)
                checked.append(read)
            }
        }
        for resource in current.resources.prefix(8)
            where LookupLimits.permitsRead(after: reads) && rank(resource.document.name) > 0 {
            guard now() < deadline else { break }
            let renewed = try currentAccess(await latest(), verifyFiles: true).catalog
            let active = try renewed.resource(resource.document.id, version: resource.document.version)
            try prefetch(active)
        }
    }

    func evidence() throws -> VerifiedEvidence {
        try VerifiedEvidence(request, consulted: consulted, operations: checked)
    }
}

extension TurnSession {
    /// Validate the whole dependency ceiling before opening the first piece of evidence.
    /// Each subsequent read gets a fresh authorization view and consumes a read slot.
    mutating func restore(_ evidence: VerifiedEvidence, latest: @Sendable () async -> ServerState) async throws {
        guard checked.isEmpty, reads == 0, calls == 0 else { throw CheckpointError() }
        let record = try evidence.checked(for: request)
        let access = try currentAccess(await latest())
        let uses = try Set(record.dependencies.map { try $0.resolve(in: access) })
        try access.validate(uses, verifyFiles: false)
        var restored = self
        restored.consulted = uses
        for skill in catalog.skills where uses.contains(skill.use(.directory)) { restored.expose(skill) }
        for doc in catalog.resources where uses.contains(doc.use(.directory)) { restored.expose(doc) }
        for read in record.operations {
            try Task.checkCancellation()
            if read.outcome != .unavailable && read.outcome != .directoryOnly &&
                !(read.outcome == .partial && read.points.isEmpty) &&
                (!read.points.isEmpty || read.operation == .search_resources || read.operation == .query_records) {
                let current = try restored.currentAccess(await latest())
                guard LookupLimits.permitsRead(after: restored.reads), now() < deadline else {
                    throw StorageError("Evidence could not be restored within the lookup limit.")
                }
                restored.reads += 1
                try restored.reopen(read, access: current)
            }
            restored.checked.append(read)
        }
        self = restored
    }

    private mutating func reopen(_ read: Read, access: TurnAccess) throws {
        let catalog = access.catalog
        let changed = StorageError("Evidence changed. Review the selection and send a new message.")
        var points = [Point]()
        switch read.operation {
        case .load_skill:
            guard let target = read.target else { throw CheckpointError() }
            let skill = try catalog.skill(target.id, version: target.version)
            try load(skill, required: false)
            guard let item = items.first(where: { $0.kind == .skill && $0.source == target }) else { throw changed }
            points = [Point(target, item.text)]
        case .search_resources, .read_resource:
            guard let target = read.target else { throw CheckpointError() }
            if let (_, name) = supplements.values.first(where: {
                $0.0.binding.id == target.id && (try? TaskBasis.fingerprint($0.1)) == target.position
            }) {
                let skill = try catalog.skill(target.id, version: target.version)
                points = [try accept(skill, name: name, target: target)]
            } else {
                let doc = try catalog.resource(target.id, version: target.version)
                guard let parts = try documents.parts(doc, required: true) else { throw changed }
                for point in read.points {
                    guard let hit = parts.first(where: { $0.location == point.location }) else { throw changed }
                    points.append(Point(hit.location, hit.text))
                    accept(hit)
                }
            }
        case .query_records:
            guard let target = read.target else { throw CheckpointError() }
            let doc = try catalog.resource(target.id, version: target.version)
            if read.points.isEmpty { _ = try documents.reader.verified(doc.document) }
            for point in read.points {
                let value = try doc.evidence(at: point.location, using: documents.reader)
                points.append(Point(point.location, value))
                add(.reference, point.location, doc.document.name, value, use: doc.use(.excerpt))
            }
        case .search_history, .read_history:
            for point in read.points {
                guard let message = access.history?.earlier.first(where: { $0.id == point.location.id }),
                      message.id != selection?.reference else { throw changed }
                points.append(accept(message, full: read.operation == .read_history))
            }
        case .search_memory:
            for point in read.points {
                guard let note = catalog.notes.first(where: {
                    $0.id == point.location.id && $0.type != .instruction && $0.version == point.location.version
                }) else { throw changed }
                let item = ContextItem(kind: .memory, source: point.location, scope: note.scope,
                    label: note.topic.isEmpty ? "Saved fact" : note.topic, text: note.value,
                    localOnly: !note.eligible, expires: note.expires)
                points.append(accept(item))
            }
        case .search_skills, .list_resources: throw CheckpointError()
        }
        guard points == read.points else { throw changed }
    }
}
