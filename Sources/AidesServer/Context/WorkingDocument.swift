import AidesCore
import AidesExecution
import Foundation

/// An index into authorized originals. Only a model-authored abstract and
/// provenance are saved, never another copy of the conversation.
struct WorkingDocument: Sendable {
    struct Source: Codable, Hashable, Sendable {
        let user: UUID
        let reply: UUID
        let revision: Int
        let stamp: String
    }

    struct Pair: Sendable {
        let source: Source
        let user: Message
        let reply: Message
        var updates: [String] = []
        var original: String {
            "User\n" + ([user.text] + updates).joined(separator: "\nUser\n") + "\nAssistant\n" + reply.text
        }
    }

    struct Change: Codable, Sendable {
        let order: Int
        let call: UUID
        let source: Source
        let creator: UUID
        let origin: UUID
        let updates: String?
        let summary: String? // nil is a restoration, not a missing summary
        let seal: String
    }

    struct Fragment: Codable, Equatable, Sendable {
        let source: Source
        var change: UUID?
        var start = 0
        var bytes: Int
        var end: Int { start + bytes }
    }

    /// A current task's committed document effects, never the summary text.
    /// The same ordinal can name another pair after a visibility change.
    struct Confirmation: Equatable, Sendable {
        let source: Source
        let call: UUID
        let handle: String
        let restored: Bool
    }

    struct Delivery: Sendable {
        let revision: UUID
        var fragments = [String: Fragment]()
        var confirmations = [Confirmation]()
        var nonce: String?
        var directory: [Slot]?
        var statusLine: String?
        var isolated = false
        var recentOnly = false
        var toolPage = false
        var prefix: Prefix?
    }

    /// Metadata only. The partial abstract lives in the active reading session.
    struct Prefix: Codable, Sendable {
        let call: UUID
        let through: Int
        let digest: String
    }

    let revision: UUID
    let order: Int
    var pairs: [Pair]
    var active: [UUID: Change]
    var changes: [UUID: Change]
    private(set) var confirmations = [Confirmation]()

    func text(_ fragment: Fragment) -> String? {
        guard let pair = pairs.first(where: { $0.source == fragment.source }) else { return nil }
        if let id = fragment.change {
            guard let change = changes[id], change.source == pair.source, let summary = change.summary,
                  fragment.start == 0, fragment.bytes == summary.utf8.count else { return nil }
            return summary
        }
        return Self.excerpt(fragment, in: pair)
    }

    static func excerpt(_ fragment: Fragment, in pair: Pair) -> String? {
        guard fragment.source == pair.source, fragment.change == nil else { return nil }
        let text = pair.original
        guard fragment.start >= 0, fragment.bytes > 0, fragment.start <= text.utf8.count,
              fragment.bytes <= text.utf8.count - fragment.start else { return nil }
        return String(bytes: text.utf8.dropFirst(fragment.start).prefix(fragment.bytes), encoding: .utf8)
    }

    func handle(_ id: UUID) -> String? {
        pairs.firstIndex { $0.reply.id == id }.map { "t" + String($0 + 1) }
    }

    func pair(_ handle: String) -> Pair? {
        guard handle.first == "t", let n = Int(handle.dropFirst()), n > 0, n <= pairs.count,
              handle == "t" + String(n) else { return nil }
        return pairs[n - 1]
    }

    static func authorized(_ request: ContextRequest) -> Bool {
        request.recordsDocument && request.permitsContinuedPlanning && request.permitsWorkspaceDiscovery &&
        request.basis?.blocksEarlierChat == false && request.basis?.blocksDiscovery == false &&
        request.selection?.reviewedInterval == nil && !request.steering.noLookup
    }

    init(_ pin: ContextRequest, state: ServerState, history: ChatHistory, device: UUID) {
        self.init(state: state, chatID: pin.scope.chatID, saved: Self.authorized(pin) ? history.saved : [],
                  device: device, pin: pin)
    }

    // A turn without the document tools can still have ordinary recent
    // history. Substitute just its current summaries, never older material.
    static func recent(_ pin: ContextRequest, state: ServerState, history: ChatHistory) -> WorkingDocument? {
        guard pin.selection?.reviewedInterval == nil, !history.automaticRecent.isEmpty else { return nil }
        let ids = Set(history.automaticRecent.map(\.id))
        let turns = history.saved.filter { ids.contains($0.reply.id) && ids.contains($0.user.id) }
        let book = WorkingDocument(state: state, chatID: pin.scope.chatID, saved: turns, device: pin.deviceID)
        return book.active.isEmpty ? nil : book
    }

    init(state: ServerState, chatID: UUID, saved: [SavedChatTurn], device: UUID, pin: ContextRequest? = nil) {
        let all = state.context.requests.values.filter { $0.scope.chatID == chatID }
            .flatMap { $0.documentChanges ?? [] }.sorted { $0.order < $1.order }
        revision = all.last?.call ?? chatID
        order = all.last?.order ?? 0
        pairs = []
        active = [:]
        changes = [:]
        guard let chat = state.app.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }) else { return }
        for turn in saved {
            let digest = LocalImport.digest(Data(turn.user.text.utf8))
            var stamp = DocumentFrame.digest("text/\(digest)/" + turn.reply.text)
            if !turn.updates.isEmpty {
                for text in turn.updates { stamp = DocumentFrame.digest(stamp + DocumentFrame.digest(text)) }
            }
            let source = Source(user: turn.user.id, reply: turn.reply.id, revision: turn.revision, stamp: "text:" + stamp)
            pairs.append(Pair(source: source, user: turn.user, reply: turn.reply, updates: turn.updates))
        }
        guard !all.isEmpty else { return }
        var runs = [UUID: Run]()
        for run in state.runs where run.chatID == chatID { runs[run.id] = run }
        let positions = Dictionary(pairs.indices.map { (pairs[$0].reply.id, $0) }, uniquingKeysWith: { a, _ in a })
        var committed = [UUID: Change]()
        for edit in all {
            // A withdrawn or unreadable revision must not revive its predecessor.
            let previous = active.removeValue(forKey: edit.source.reply)
            committed.removeValue(forKey: edit.source.reply)
            guard let index = positions[edit.source.reply], let run = runs[edit.creator] else { continue }
            if edit.summary != nil {
                let live = pairs[index]
                // Older encoders used a different source stamp. Reuse the
                // sealed identity only after rechecking every byte of the
                // isolated original, including each preceding page.
                let legacy = live.updates.isEmpty && edit.source.stamp.utf8.count == 64 &&
                    edit.source.stamp.allSatisfy(\.isHexDigit)
                guard live.source.user == edit.source.user, live.source.revision == edit.source.revision,
                      legacy || live.source == edit.source else { continue }
                let pair = Pair(source: edit.source, user: live.user, reply: live.reply, updates: live.updates)
                guard Self.accepts(edit, for: pair, run: run, chat: chat, pin: pin, device: device, state: state)
                else { continue }
                pairs[index] = pair
                active[edit.source.reply] = edit
                changes[edit.call] = edit
            } else {
                guard previous?.source == edit.source,
                      edit.seal == Self.seal(edit.source, call: edit.call, origin: edit.origin, text: "")
                else { continue }
            }
            // Don't present an earlier turn's summary, a proposal, a
            // superseded edit or a temporary read as a new write.
            guard let pin, edit.creator == pin.taskID, edit.origin == pin.origin,
                  edit.updates == (try? pin.steering.editStamp()),
                  let call = state.context.calls[edit.call], call.taskID == pin.taskID,
                  call.attemptID == pin.attemptID, call.modelID == pin.modelID,
                  call.purpose == .lookup, call.subagent == nil, call.documentFrame != nil,
                  call.dispatchedAt != nil, call.receivedAt != nil else { continue }
            committed[edit.source.reply] = edit
        }
        if !committed.isEmpty {
            for (index, pair) in pairs.enumerated() {
                guard let change = committed[pair.source.reply] else { continue }
                confirmations.append(.init(source: pair.source, call: change.call, handle: "t\(index + 1)",
                                           restored: change.summary == nil))
            }
        }
    }

    /// Reopen a specific summary or validate its use in a later reply.
    /// Both cases require the same independent original and author checks.
    static func accepts(_ edit: Change, for pair: Pair, run: Run, chat: Chat, pin: ContextRequest?,
                        device: UUID, state: ServerState) -> Bool {
        guard edit.source == pair.source, let summary = edit.summary,
              state.context.forgotten[pair.user.id] == nil, state.context.forgotten[pair.reply.id] == nil,
              let owner = state.context.requests[edit.creator], owner.origin == edit.origin,
              owner.scope.chatID == chat.id, owner.scope.workspaceID == state.workspaceID,
              (try? state.resolve(chat))?.path == owner.scope.path, owner.needsNewApproval != true,
              owner.preferenceRevision == state.app.settings.preferenceRevision, owner.basis?.attachmentDigest == nil,
              (try? owner.steering.editStamp()) == edit.updates, owner.recordsDocument,
              (try? owner.steering.validateDevices(in: state)) != nil,
              owner.steering.entries.allSatisfy({
                  HistoryClassification.level($0.text) == .ordinary && state.context.forgotten[$0.id] == nil
              }),
              state.context.forgotten[owner.origin] == nil,
              state.context.forgotten[edit.creator] == nil,
              run.id == edit.creator, run.chatID == chat.id, run.id == pin?.taskID || run.status == .completed || run.status == .running,
              let origin = chat.messages.first(where: run.matches), origin.id == edit.origin,
              origin.handoff == nil, origin.privateReplyExpiry == nil, origin.notificationKind == nil,
              origin.attachments?.isEmpty != false, HistoryClassification.level(origin.text) == .ordinary,
              state.projectedMessage(origin, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(origin.text.utf8),
              let call = state.context.calls[edit.call], call.taskID == edit.creator, call.modelID == owner.modelID,
              call.purpose == .lookup, call.receivedAt != nil, call.dispatchedAt != nil,
              call.subagent == nil, let frame = call.documentFrame, frame.isolated == true,
              let part = frame.entries.first?.fragment, part.source == pair.source, part.change == nil,
              Self.validPrefix(of: pair, frame: frame, owner: owner, state: state),
              let excerpt = Self.excerpt(part, in: pair), frame.entries.first?.digest == DocumentFrame.digest(excerpt),
              frame.entries.count == 2 + owner.steering.entries.count,
              frame.entries[1].id == origin.id, frame.entries[1].digest == DocumentFrame.digest(origin.text),
              zip(frame.entries.dropFirst(2), owner.steering.entries).allSatisfy({
                  $0.id == $1.id && $0.update == true && $0.digest == DocumentFrame.digest($1.text)
              }),
              edit.seal == Self.seal(edit.source, call: edit.call, origin: edit.origin, text: summary),
              HistoryClassification.level(summary) == .ordinary, ServerState.safeNote(summary) else { return false }
        return true
    }

    static func seal(_ source: Source, call: UUID, origin: UUID, text: String) -> String {
        DocumentFrame.digest("\(source.user)/\(source.reply)/\(source.revision)/\(source.stamp)/\(call)/\(origin)/" + text)
    }
}

extension ServerState {
    func liveDocument(_ pin: ContextRequest, recentOnly: Bool = false) throws -> WorkingDocument {
        guard recentOnly || WorkingDocument.authorized(pin), let run = runs.first(where: { $0.id == pin.taskID }),
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID }),
              let model = replyProfile(for: run),
              context.forgotten[pin.origin] == nil else { throw ObsoleteAttempt() }
        try validateRequest(run, model: model)
        let origin = try run.acceptedInput(in: chat, request: pin)
        let history = ChatHistory(self, chat: chat, before: origin.index, work: run, local: model.kind.isLocal)
        if recentOnly {
            guard let book = WorkingDocument.recent(pin, state: self, history: history) else { throw ObsoleteAttempt() }
            return book
        }
        return WorkingDocument(pin, state: self, history: history, device: pin.deviceID)
    }
}

extension WorkingDocument {
    /// Every page linked by the running abstract must have been received,
    /// in order, in this same attempt, with the same original bytes.
    static func validPrefix(of pair: Pair, frame: DocumentFrame, owner: ContextRequest, state: ServerState) -> Bool {
        var latest = frame
        var end = pair.original.utf8.count
        while true {
            guard latest.isolated == true, let page = latest.entries.first?.fragment,
                  page.source == pair.source, page.change == nil, page.start >= 0, page.start < end,
                  page.bytes == end - page.start, let bytes = try? TurnReadingPages.bytes(pair.original, in: page.start..<end),
                  latest.entries.first?.digest == DocumentFrame.digest(bytes) else { return false }
            guard let previous = latest.prefix else { return page.start == 0 }
            guard previous.through == page.start, previous.through > 0, previous.digest.utf8.count == 64,
                  let call = state.context.calls[previous.call], call.taskID == owner.taskID,
                  call.attemptID == owner.attemptID, call.modelID == owner.modelID, call.purpose == .lookup,
                  call.dispatchedAt != nil, call.receivedAt != nil, call.subagent == nil,
                  let older = call.documentFrame, older.ordinal < latest.ordinal,
                  older.entries.count == latest.entries.count,
                  zip(older.entries.dropFirst(), latest.entries.dropFirst()).allSatisfy({
                      $0.id == $1.id && $0.digest == $1.digest && $0.role == $1.role && $0.update == $1.update
                  }) else { return false }
            latest = older
            end = previous.through
        }
    }
}
