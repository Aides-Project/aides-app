import AidesCore
import Foundation
import Vapor

extension ServerState {
    var memorySettings: MemorySettings {
        let pending = reviewableSuggestions()
        var result = MemorySettings(revision: contextRevision ?? 0,
            notes: context.notes.values.filter {
                $0.status != .superseded && !$0.isGoalPreview &&
                    (!$0.automatic || $0.status != .candidate || pending.contains($0.id))
            }.sorted { $0.updated > $1.updated },
            disabled: disabledMemory ?? [])
        result.refinementModelID = refinementModelID
        result.excluded = Set((contextVisibility ?? [:]).compactMap { $0.value == 0 ? $0.key : nil })
        return result
    }

    func includesOriginal(_ origin: UUID, through cutoff: Int) -> Bool {
        guard let floor = contextVisibility?[origin] else { return true }
        return floor > 0 && floor <= cutoff
    }

    func validateScope(_ scope: ContextScope) throws {
        switch scope {
        case .global: return
        case .area(let id): try requireArea(id)
        case .chat(let id): guard app.chats.contains(where: { $0.id == id }) else { throw Abort(.notFound) }
        case .project(let id): guard app.projects.contains(where: { $0.id == id }) else { throw Abort(.notFound) }
        }
    }

    mutating func editContext(_ revision: Int, device: UUID) throws {
        try beginContextEdit(revision, device: device)
        revise()
    }

    /// A transaction that also transitions runs calls revise() once, after
    /// recording all changes against the same upcoming journal revision.
    mutating func beginContextEdit(_ revision: Int, device: UUID) throws {
        try requirePairedDevice(device)
        guard contextRevision == revision else { throw Abort(.conflict, reason: "Context changed. Reload and retry.") }
        contextRevision = revision + 1
    }

    mutating func editMemory(_ edit: MemoryEdit, device: UUID) throws {
        try editContext(edit.revision, device: device)
        switch edit.change {
        case let .exclude(origin, exclude):
            guard app.chats.contains(where: { chat in
                chat.archivedAt == nil && chat.messages.contains { $0.id == origin && $0.role == .user }
            }) else { throw Abort(.notFound) }
            guard exclude == includesOriginal(origin, through: app.revision) else { return }
            if contextVisibility == nil { contextVisibility = [:] }
            let floor = exclude ? 0 : app.revision
            contextVisibility?[origin] = floor
            if exclude {
                context.notes = context.notes.filter { !$0.value.automatic || $0.value.source != origin }
                context.summaries = context.summaries.filter { $0.value.user != origin }
            }
        case .refinement(let id):
            if let id {
                guard app.models.contains(where: { $0.id == id && $0.kind == .mlx && $0.supportsLocalReview }) else {
                    throw Abort(.badRequest, reason: "Select an installed local model.")
                }
            }
            if refinementModelID != id { refinementEpoch = UUID() }
            refinementModelID = id
        case .automatic(let scope, let enabled):
            try validateScope(scope)
            var disabled = disabledMemory ?? []
            if disabled.contains(scope) == enabled {
                if automaticEpochs == nil { automaticEpochs = [:] }
                automaticEpochs?[scope] = UUID()
            }
            if enabled { disabled.remove(scope) } else { disabled.insert(scope) }
            disabledMemory = disabled
        case .forget(let id):
            guard let old = context.notes.removeValue(forKey: id) else { throw Abort(.notFound) }
            if let source = old.source {
                // A manual memory can point to a reply, while legacy summaries
                // refer to the originating user message.
                var origins: Set<UUID> = [source]
                if let run = runs.first(where: { $0.id == source && $0.status == .completed }) {
                    origins.insert(run.inputMessageID)
                }
                for origin in origins { context.forgotten[origin] = true }
                context.notes = context.notes.filter { _, note in
                    !note.automatic || note.source.map(origins.contains) != true
                }
                context.summaries = context.summaries.filter { !origins.contains($0.value.user) }
            }
        case .save(let proposal):
            try validateScope(proposal.scope)
            let prior = context.notes[proposal.id]
            if let prior, prior.status == .candidate,
               (prior.expires ?? .distantFuture) <= .now ||
               (prior.automatic && !reviewableSuggestions(for: prior.source).contains(prior.id)) {
                throw Abort(.conflict, reason: "Open the original message to review and save this memory again.")
            }
            guard (prior?.version ?? 0) == proposal.version, proposal.status != .superseded,
                  prior?.status != .superseded else { throw Abort(.conflict) }
            // The expiry picker can go stale between review and submission.
            // An immediately unusable proposal must not retire a live default.
            guard (proposal.expires ?? .distantFuture) > .now else {
                throw Abort(.conflict, reason: "This memory changed or was removed. Review your draft before saving.")
            }
            var record = proposal
            record.value = try AidesService.required(record.value, max: 2000)
            record.topic = try AidesService.optional(record.topic, max: 100)
            guard record.modelContentLevel != .credential, Self.safeNote(record.value + " " + record.topic) else {
                throw Abort(.badRequest, reason: "Remove credentials before saving memory.")
            }
            if record.type == .instruction {
                switch record.scope {
                case .area, .project: break
                default: throw Abort(.badRequest)
                }
                record.topic = "defaults"
            }
            if let source = record.source {
                guard let chat = app.chats.first(where: { $0.messages.contains { $0.id == source } }),
                      let message = chat.messages.first(where: { $0.id == source }),
                      try resolve(chat).path.contains(record.scope), record.type != .instruction,
                      !preferredNameMessage(source), message.privateReplyExpiry == nil, message.handoff == nil,
                      message.role == .user || (message.role == .assistant && record.scope == .chat(chat.id)
                          && context.traces[source]?.restricted != true)
                else { throw Abort(.forbidden) }
                // Sharing an explicit fact does not grant replay or export permission to its chat.
                record.eligible = false
            }
            if let prior {
                guard prior.source == record.source, prior.type == record.type else { throw Abort(.forbidden) }
            }
            record.automatic = false
            record.generation = UUID()
            record.updated = .now
            record.version = (prior?.version ?? 0) + 1
            record.revision = app.revision
            // Only the host can link versions. An in-place correction to
            // the same subject retains the previous replacement link.
            record.replaces = prior?.scope == record.scope && prior?.topic == record.topic ? prior?.replaces : nil
            if !record.topic.isEmpty && record.status == .confirmed {
                supersede(&record)
            }
            if let source = record.source {
                // The message menu creates a separate fact ID. Close this
                // original's pending review, not other user-authored notes,
                // even when another chat contains exactly the same words.
                for (id, note) in context.notes where note.source == source && note.automatic && note.status == .candidate {
                    context.notes[id] = nil
                }
                for (id, turn) in context.summaries where turn.user == source { context.summaries[id] = nil }
            }
            context.notes[record.id] = record
        }
    }

    private mutating func supersede(_ record: inout ContextNote) {
        // Multiple older rows can exist in imported states. Link the latest
        // one deterministically and keep every superseded ID unavailable.
        var prior: ContextNote?
        for old in context.notes.values where old.id != record.id && old.scope == record.scope &&
            old.status == .confirmed && old.type == record.type && old.topic == record.topic {
            context.notes[old.id]?.status = .superseded
            if let previous = prior, (previous.revision, previous.id.uuidString) >= (old.revision, old.id.uuidString) {
                continue
            }
            prior = old
        }
        if let prior { record.replaces = prior.id }
    }

    static func safeNote(_ text: String) -> Bool {
        (try? CloudBoundary.validate(text, local: true)) != nil &&
        text.range(of: #"[A-Za-z0-9_\-]{40,}"#,
                   options: .regularExpression) == nil
    }

    /// Reconcile pending decisions when displaying or confirming them, not
    /// on the chat path. Visit each affected conversation at most once.
    private func reviewableSuggestions(for origin: UUID? = nil) -> Set<UUID> {
        var pending = [UUID: [ContextNote]]()
        var chats = Set<UUID>()
        for note in context.notes.values where note.automatic && note.status == .candidate && note.type == .decision {
            guard case .chat(let chat) = note.scope, let source = note.source,
                  origin == nil || source == origin, context.forgotten[source] == nil else { continue }
            pending[source, default: []].append(note)
            chats.insert(chat)
        }
        guard !pending.isEmpty else { return [] }
        // Older versions could leave a second suggestion next to a manual
        // save. Never let such a copy restore a corrected or expired value.
        for note in context.notes.values where !note.automatic {
            if let source = note.source { pending[source] = nil }
        }
        var completed = [UUID: Int]()
        for (index, run) in runs.enumerated() where run.status == .completed && pending[run.inputMessageID] != nil {
            completed[run.id] = index
        }
        var result = Set<UUID>()
        for chat in app.chats where chats.contains(chat.id) && chat.archivedAt == nil {
            guard let scope = try? resolve(chat) else { continue }
            for index in chat.messages.indices.dropLast() {
                let user = chat.messages[index]
                guard let group = pending[user.id], user.role == .user, user.attachments?.isEmpty != false,
                      user.handoff == nil, user.privateReplyExpiry == nil else { continue }
                let reply = chat.messages[index + 1]
                guard reply.role == .assistant, reply.privateReplyExpiry == nil,
                      let position = completed[reply.id], runs[position].chatID == chat.id, runs[position].matches(user),
                      let pin = context.requests[reply.id], pin.origin == user.id, pin.taskID == reply.id,
                      pin.scope.workspaceID == scope.workspaceID, pin.scope.path == scope.path,
                      app.devices.contains(where: { $0.id == pin.deviceID }),
                      pin.basis?.recall?.excludesHistory != true, pin.basis?.sourceLimits?.suggestions != false,
                      !pin.steering.excludesHistory,
                      includesOriginal(user.id, through: pin.cutoff),
                      context.mail[reply.id] == nil else { continue }
                let trace = context.traces[reply.id]
                guard trace?.localHistory == nil, trace?.localMemory == nil,
                      trace?.restricted != true || trace?.localReplayRevision == pin.scope.revision else { continue }
                if let basis = pin.basis {
                    guard trace?.completedAtRevision != nil,
                          (try? TaskBasis.fingerprint(user)) == basis.originDigest else { continue }
                }
                // Direct proposals use the reply ID and must match the full
                // message, not the 320-character preview used by old hosts.
                let items = group.filter { $0.scope == .chat(chat.id) }
                if let direct = items.first(where: { $0.id == reply.id }) {
                    if direct.value.utf8.elementsEqual(user.text.utf8) { result.insert(direct.id) }
                } else if let quote = items.min(by: { $0.id.uuidString < $1.id.uuidString }),
                          items.allSatisfy({ $0.value.utf8.elementsEqual(user.text.utf8) }) {
                    result.insert(quote.id)
                }
            }
        }
        return result
    }
}

extension ContextNote {
    var isGoalPreview: Bool { automatic && type == .goal }

    var reusableLocalFact: Bool {
        (type == .fact || type == .decision) && status == .confirmed && !automatic &&
            source == nil && generation != nil && version > 0 && expires == nil &&
            modelContentLevel == .ordinary
    }

    var modelContentLevel: CloudBoundary.Level {
        // A topic is another user-authored string, never a schema key.
        // Preserve the component checks and a value split across the boundary.
        let fields = CloudBoundary.classify(value, inherited: CloudBoundary.classify(topic))
        guard fields != .credential, !topic.isEmpty else { return fields }
        return CloudBoundary.classify(topic + "\n" + value, inherited: fields)
    }

    func availableForRead(through revision: Int) -> Bool {
        !isGoalPreview && status == .confirmed && self.revision <= revision && (expires ?? .distantFuture) > .now
    }
}

struct NoteSource: ContextSource {
    let notes: [ContextNote]
    /// Only a structured search supplies a query.
    let query: String?
    let cutoff: Int
    let excluded: Set<UUID>
    /// Exact approved note IDs frozen for this cloud reply, never search terms.
    var selected: Set<UUID> = []

    func items(in scope: ResolvedScope, purpose: ContextPurpose, budget: Int) throws -> [ContextItem] {
        let (constraints, ranked) = try rankedItems(in: scope, purpose: purpose, budget: budget)
        var remaining = budget
        return constraints + ranked.filter { item in
            let units = max(1, item.text.utf8.count / 2)
            guard units <= remaining else { return false }
            remaining -= units
            return true
        }.prefix(16)
    }

    /// The cursor is in the authorized matches, before fitting. Do not
    /// silently skip a large fact to fill a page with later, smaller ones.
    func page(in scope: ResolvedScope, offset: Int, budget: Int) throws -> (items: [ContextItem], total: Int) {
        let (_, ranked) = try rankedItems(in: scope, purpose: .reply, budget: budget)
        var remaining = budget
        var page = [ContextItem]()
        for item in ranked.dropFirst(offset).prefix(8) {
            // This is a packing target. One saved fact (e.g. 2,000 Han
            // characters) can be larger. Keep it whole for window fitting.
            let units = max(1, item.text.utf8.count / 2)
            guard page.isEmpty || units <= remaining else { break }
            page.append(item)
            remaining -= units
        }
        return (page, ranked.count)
    }

    private func rankedItems(in scope: ResolvedScope, purpose: ContextPurpose,
                             budget: Int) throws -> ([ContextItem], [ContextItem]) {
        guard purpose == .reply else { return ([], []) }
        let search = query.map { HistoryQuery($0) }
        var result: [ContextItem] = []
        for level in scope.path {
            for note in notes where note.scope == level && note.availableForRead(through: cutoff) {
                if note.type == .instruction {
                    result += try StandingRequirement(scope: level, id: note.id, revision: note.version,
                        text: note.value, eligible: note.eligible, expires: note.expires).items(in: scope, purpose: purpose, budget: budget)
                    continue
                }
                if let source = note.source, excluded.contains(source) && note.automatic { continue }
                let required = selected.contains(note.id)
                if !required {
                    guard let search, search.score(note.topic) > 0 || search.score(note.value) > 0 else { continue }
                }
                result.append(.init(kind: .memory, source: .init(note.id, version: note.version), scope: level,
                    label: note.topic.isEmpty ? "Saved fact" : note.topic, text: note.value,
                    required: required, localOnly: !note.eligible, expires: note.expires))
            }
        }
        let constraints = result.filter(\.required)
        guard selected.isEmpty || selected.isSubset(of: Set(constraints.map { $0.source.id })) else {
            throw StorageError("Selected material is unavailable or has not been approved.")
        }
        let ranked = result.filter { !$0.required }.sorted {
            if $0.scope != $1.scope {
                return (scope.path.firstIndex(of: $0.scope) ?? 0) > (scope.path.firstIndex(of: $1.scope) ?? 0)
            }
            return $0.source.id.uuidString < $1.source.id.uuidString
        }
        return (constraints, ranked)
    }
}

func registerMemoryRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.get("context", "memory") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        return try json(state.memorySettings)
    }
    api.post("context", "memory") { request in
        let device = try await service.authenticatedDevice(request)
        let edit = try decode(MemoryEdit.self, request)
        return try await json(service.store.update { state in
            try state.editMemory(edit, device: device)
            return state.memorySettings
        })
    }
}
