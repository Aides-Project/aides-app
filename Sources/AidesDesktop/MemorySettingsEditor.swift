import AidesCore
import Foundation

/// A message can only be saved along its own path. The server checks the
/// authenticated device, trace and current path again when writing the note.
struct MemoryScopeOptions {
    let scopes: [ContextScope]
    var canChoose: Bool { scopes.count > 1 }

    /// Mirrors the current location for display only. A moved or missing
    /// project must not be attributed to the last area the user visited.
    static func parents(of scope: ContextScope, in state: AppState) -> [ContextScope]? {
        switch scope {
        case .chat(let id):
            guard let chat = state.chats.first(where: { $0.id == id }) else { return nil }
            if let projectID = chat.projectID {
                guard let project = state.projects.first(where: { $0.id == projectID }),
                      chat.areaID == nil || chat.areaID == project.areaID,
                      let rest = parents(of: .project(projectID), in: state) else { return nil }
                return [.project(projectID)] + rest
            }
            guard let areaID = chat.areaID else { return [.global] }
            return state.areas.contains { $0.id == areaID } ? [.area(areaID), .global] : nil
        case .project(let id):
            guard let project = state.projects.first(where: { $0.id == id }) else { return nil }
            guard let areaID = project.areaID else { return [.global] }
            return state.areas.contains { $0.id == areaID } ? [.area(areaID), .global] : nil
        case .area(let id): return state.areas.contains { $0.id == id } ? [.global] : nil
        case .global: return []
        }
    }

    static func disabledParent(of scope: ContextScope, state: AppState, disabled: Set<ContextScope>) -> ContextScope? {
        guard scope != .global, !disabled.contains(scope) else { return nil }
        if disabled.contains(.global) { return .global }
        return parents(of: scope, in: state)?.first(where: disabled.contains)
    }

    init(state: AppState, initial: ContextScope, message: Message?) {
        if let message {
            guard case .chat(let id) = initial,
                  let chat = state.chats.first(where: { $0.id == id }),
                  message.privateReplyExpiry == nil, message.handoff == nil, message.role != .system,
                  chat.messages.contains(message) else { scopes = []; return }
            var path = [initial]
            if message.role == .user {
                guard let parents = Self.parents(of: initial, in: state) else { scopes = []; return }
                path += parents
            }
            scopes = path
            return
        }
        let all = [.global] + state.areas.map { ContextScope.area($0.id) }
            + state.projects.map { ContextScope.project($0.id) }
            + state.chats.map { ContextScope.chat($0.id) }
        scopes = initial == .global ? all : all.filter { $0 == initial }
    }
}

struct MemorySections {
    var candidates = [ContextNote]()
    var saved = [ContextNote]()
    var instructions = [ContextNote]()
    let showsSearch: Bool
    let noMatches: Bool

    static func current(_ settings: MemorySettings, scope: ContextScope) -> Self {
        Self(settings, scope: scope, search: "", activeAt: .now)
    }

    init(_ settings: MemorySettings, scope: ContextScope, search: String, activeAt: Date? = nil) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        for note in settings.notes where note.scope == scope && note.status != .superseded {
            if let activeAt, note.status != .confirmed || (note.expires ?? .distantFuture) <= activeAt ||
                ModelContent.classify(note.value) == .credential { continue }
            if note.type == .instruction {
                instructions.append(note)
            } else if query.isEmpty || note.topic.localizedStandardContains(query) || note.value.localizedStandardContains(query) {
                if note.status == .candidate { candidates.append(note) }
                else { saved.append(note) }
            }
        }
        // Keep an active filter clearable even if sync removes the last result.
        let empty = candidates.isEmpty && saved.isEmpty
        showsSearch = !search.isEmpty || !empty
        noMatches = !query.isEmpty && empty
    }

    /// Retain the user's filter unless it would hide the saved result.
    func contains(_ id: UUID) -> Bool {
        saved.contains { $0.id == id } || candidates.contains { $0.id == id } || instructions.contains { $0.id == id }
    }
}

struct MemorySettingsEditor {
    enum Destination: Equatable {
        case scope(ContextScope), add(NoteType), edit(UUID), cancel
    }

    private(set) var scope: ContextScope
    private(set) var settings: MemorySettings?
    private var original: ContextNote?
    var draft: ContextNote?
    var pending: Destination?
    let fromMessage: Bool

    init(initial: ContextScope = .global, message: Message? = nil, excerpt: String? = nil) {
        scope = initial
        fromMessage = message != nil
        if let message {
            // nil means there was no selection. A stale or invalid selection
            // must never silently broaden the proposal to the whole message.
            let source = message.text
            let value = excerpt.map { source.range(of: $0, options: .literal) == nil ? "" : $0 } ?? source
            let note = ContextNote(scope: initial, value: value, source: message.id)
            draft = note
            original = note
        }
    }

    // Older hosts can still return a model preference. It may be
    // removed explicitly, even if the model has since been uninstalled.
    var canClearRefinement: Bool {
        scope == .global && !fromMessage && settings?.refinementModelID != nil
    }

    var supportsInstructions: Bool {
        switch scope {
        case .area, .project: true
        case .global, .chat: false
        }
    }

    var dirty: Bool {
        guard let draft, let original else { return false }
        return draft.topic != original.topic || draft.value != original.value ||
            draft.eligible != original.eligible || draft.scope != original.scope || draft.expires != original.expires
    }

    var current: ContextNote? {
        guard let draft else { return nil }
        return settings?.notes.first { $0.id == draft.id && $0.scope == scope && $0.status != .superseded }
    }

    var conflict: Bool {
        guard let draft, let settings else { return false }
        // A successful save may be visible via sync before its receipt arrives.
        if let current { return current.version != draft.version }
        if draft.version == 0 {
            return draft.type == .instruction && settings.notes.contains {
                $0.scope == scope && $0.type == .instruction && $0.status != .superseded
            }
        }
        return true
    }

    var valid: Bool {
        guard let draft, draft.scope == scope, !conflict,
              draft.type != .instruction || supportsInstructions, (draft.expires ?? .distantFuture) > .now else { return false }
        let value = draft.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let topic = draft.topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= 2000 && value.utf8.count <= 8000 &&
            topic.count <= 100 && topic.utf8.count <= 400
    }

    mutating func navigate(_ destination: Destination, discarding: Bool = false) {
        if case .scope(let target) = destination {
            if target == scope { return }
            if fromMessage {
                // The short editor retargets the same draft, without destroying it.
                scope = target
                draft?.scope = target
                return
            }
        }
        if dirty && !discarding { pending = destination; return }
        pending = nil
        switch destination {
        case .scope(let target):
            scope = target
            begin(nil)
        case .add(let type):
            guard type != .instruction || supportsInstructions else { return }
            var note = ContextNote(scope: scope, type: type, value: "")
            // Only new, manually entered facts follow the model preference.
            // Host-side sensitivity checks and cloud approval still apply.
            note.eligible = type == .fact
            begin(note)
        case .edit(let id):
            guard let note = settings?.notes.first(where: { $0.id == id && $0.scope == scope && $0.status != .superseded })
            else { return }
            begin(note)
        case .cancel: begin(nil)
        }
    }

    private mutating func begin(_ note: ContextNote?) {
        original = note
        draft = note
    }

    /// Never restore a removed note or borrow a peer's cloud permission.
    /// After explicit review, rebase only user-editable content on the live note.
    mutating func resolveConflict(keepDraft: Bool) {
        guard conflict else { return }
        guard !keepDraft || current != nil else { return }
        let local = draft
        let editedExpiry = local?.expires != original?.expires
        begin(current)
        if keepDraft, let local {
            draft?.topic = local.topic
            draft?.value = local.value
            if editedExpiry { draft?.expires = local.expires }
            if !local.eligible { draft?.eligible = false }
        }
    }

    mutating func receive(_ snapshot: MemorySettings, savedDraft: UUID? = nil) {
        guard snapshot.revision >= (settings?.revision ?? 0) else { return }
        settings = snapshot
        if let savedDraft, savedDraft == draft?.id { begin(nil) }
    }

    /// Open exactly the cited revision. A stale citation may not redirect
    /// edits to a replacement, a different scope or a candidate.
    mutating func open(_ source: ContextCitation, scopes: [ContextScope]) -> Bool {
        guard !fromMessage, draft == nil,
              let note = settings?.notes.first(where: { $0.id == source.location.id }),
              note.status == .confirmed, note.version == source.location.version,
              (note.expires ?? .distantFuture) > .now, scopes.contains(note.scope),
              source.kind == (note.type == .instruction ? .instruction : .memory)
        else { return false }
        scope = note.scope
        begin(note)
        return true
    }

    /// Deleting uses only an ID on the wire. Bind confirmation to the live
    /// version, including changes of status that need not bump that version.
    func canForget(_ preview: ContextNote) -> Bool {
        guard preview.scope == scope, preview.id != draft?.id, preview.status != .superseded else { return false }
        return settings?.notes.contains {
            $0.id == preview.id && $0.scope == preview.scope && $0.version == preview.version &&
            $0.status == preview.status && $0.type == preview.type && $0.source == preview.source &&
            $0.topic == preview.topic && $0.value == preview.value
        } == true
    }

    func request(_ change: MemoryChange) -> MemoryEdit? {
        guard let settings else { return nil }
        switch change {
        case .exclude(let id, let hidden):
            guard fromMessage, draft?.source == id, let excluded = settings.excluded,
                  excluded.contains(id) != hidden else { return nil }
        case .save(let note):
            guard note.scope == scope else { return nil }
            if let draft, note.id == draft.id {
                guard valid, note.version == draft.version else { return nil }
                return MemoryEdit(settings.revision, .save(draft))
            }
            guard var candidate = settings.notes.first(where: {
                $0.id == note.id && $0.scope == scope && $0.version == note.version && $0.status == .candidate
            }), (candidate.expires ?? .distantFuture) > .now else { return nil }
            candidate.status = .confirmed
            return MemoryEdit(settings.revision, .save(candidate))
        case .forget(let id):
            guard id != draft?.id, settings.notes.contains(where: {
                $0.id == id && $0.scope == scope && $0.status != .superseded
            }) else { return nil }
        case .automatic(let target, _): guard target == scope else { return nil }
        case .refinement(let id): guard id == nil && canClearRefinement else { return nil }
        }
        return MemoryEdit(settings.revision, change)
    }
}
