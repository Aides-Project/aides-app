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
        var original: String { "User\n" + user.text + "\nAssistant\n" + reply.text }
    }

    struct Change: Codable, Sendable {
        let order: Int
        let call: UUID
        let source: Source
        let creator: UUID
        let origin: UUID
        let originalFloor: Int?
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
        let all = state.context.requests.values.filter { $0.scope.chatID == pin.scope.chatID }
            .flatMap { $0.documentChanges ?? [] }.sorted { $0.order < $1.order }
        revision = all.last?.call ?? pin.scope.chatID
        order = all.last?.order ?? 0
        pairs = []
        active = [:]
        changes = [:]
        guard Self.authorized(pin), let target = pin.basis?.target,
              let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              let before = chat.messages.firstIndex(where: { $0.id == pin.origin })
        else { return }
        let automatic = Set(history.automaticRecent.map(\.id))
        let local = target.provider.isLocal
        let earlier = Set(history.earlier.map(\.id))
        let adapter = MemoryWorkspaceAdapter()
        let frozen = pin.basis?.workspaceRead?.frozen(for: adapter)
        var runs = [UUID: Run]()
        for run in state.runs where run.chatID == chat.id { runs[run.id] = run }
        let messages = chat.messages
        for i in messages.indices.prefix(before) where i + 1 < before && messages[i].role == .user {
            let user = messages[i], reply = messages[i + 1]
            guard reply.role == .assistant, history.order[user.id] == i, history.order[reply.id] == i + 1,
                  let prior = state.context.requests[reply.id], prior.modelID == pin.modelID,
                  prior.basis?.target.sameHistoryRecipient(as: target) == true,
                  prior.connectionID == pin.connectionID, prior.credentialRevision == pin.credentialRevision,
                  let trace = state.context.traces[reply.id], (!trace.restricted || history.documentPairs.contains(reply.id)), let end = trace.completedAtRevision,
                  prior.basis?.attachmentDigest == nil, prior.sensitiveReply == nil, prior.handoffDigest == nil,
                  prior.origin == user.id, prior.scope.path == pin.scope.path,
                  let run = runs[reply.id], run.matches(user), run.status == .completed,
                  [user, reply].allSatisfy({ message in
                      message.privateReplyExpiry == nil && message.notificationKind == nil &&
                      message.attachments?.isEmpty != false && state.context.forgotten[message.id] == nil &&
                      HistoryClassification.level(message.text) == .ordinary &&
                      state.projectedMessage(message, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(message.text.utf8)
                  }) else { continue }
            if !automatic.contains(user.id) || !automatic.contains(reply.id) {
                if local {
                    guard earlier.contains(user.id), earlier.contains(reply.id) else { continue }
                } else {
                    guard let frozen, adapter.permitsRecall(run, in: chat, at: i, state: state, request: pin, frozen: frozen)
                    else { continue }
                }
            }
            let floor = state.contextVisibility?[user.id] ?? -1
            let stamp = Self.sourceStamp(run: run, floor: floor, reply: reply)
            let source = Source(user: user.id, reply: reply.id, revision: end, stamp: stamp)
            pairs.append(Pair(source: source, user: user, reply: reply))
        }

        let allowed = Dictionary(pairs.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        var committed = [UUID: Change]()
        for edit in all {
            // A withdrawn or unreadable revision must not revive its predecessor.
            let previous = active.removeValue(forKey: edit.source.reply)
            committed.removeValue(forKey: edit.source.reply)
            guard let pair = allowed[edit.source], let run = runs[edit.creator] else { continue }
            if edit.summary != nil {
                guard Self.accepts(edit, for: pair, run: run, chat: chat, pin: pin, device: device, state: state)
                else { continue }
                active[edit.source.reply] = edit
                changes[edit.call] = edit
            } else {
                guard previous?.source == edit.source,
                      edit.seal == Self.seal(edit.source, call: edit.call, origin: edit.origin, text: "")
                else { continue }
            }
            // Don't present an earlier turn's summary, a proposal, a
            // superseded edit or a temporary read as a new write.
            guard edit.creator == pin.taskID, edit.origin == pin.origin,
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
    static func accepts(_ edit: Change, for pair: Pair, run: Run, chat: Chat, pin: ContextRequest,
                        device: UUID, state: ServerState) -> Bool {
        guard edit.source == pair.source, let summary = edit.summary, let target = pin.basis?.target,
              let owner = state.context.requests[edit.creator], owner.origin == edit.origin,
              owner.scope.path == pin.scope.path, owner.scope.workspaceID == pin.scope.workspaceID,
              owner.basis?.target == target, owner.basis?.method == pin.basis?.method,
              owner.modelID == pin.modelID, owner.connectionID == pin.connectionID,
              owner.credentialRevision == pin.credentialRevision, owner.needsNewApproval != true,
              owner.preferenceRevision == state.app.settings.preferenceRevision,
              owner.preferenceRevision == pin.preferenceRevision, owner.basis?.attachmentDigest == nil,
              (try? owner.steering.editStamp()) == edit.updates, owner.recordsDocument,
              (try? owner.steering.validateDevices(in: state)) != nil,
              owner.steering.entries.allSatisfy({
                  HistoryClassification.level($0.text) == .ordinary && state.context.forgotten[$0.id] == nil &&
                  state.includesOriginal($0.id, through: state.app.revision)
              }),
              state.contextVisibility?[owner.origin] == edit.originalFloor,
              state.includesOriginal(owner.origin, through: pin.cutoff), state.context.forgotten[owner.origin] == nil,
              state.context.forgotten[edit.creator] == nil,
              run.id == edit.creator, run.chatID == chat.id, run.id == pin.taskID || run.status == .completed,
              let origin = chat.messages.first(where: run.matches), origin.id == edit.origin,
              origin.handoff == nil, origin.privateReplyExpiry == nil, origin.notificationKind == nil,
              origin.attachments?.isEmpty != false, HistoryClassification.level(origin.text) == .ordinary,
              state.projectedMessage(origin, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(origin.text.utf8),
              let call = state.context.calls[edit.call], call.taskID == edit.creator, call.modelID == pin.modelID,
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

    static func sourceStamp(run: Run, floor: Int, reply: Message) -> String {
        DocumentFrame.digest("\(floor)/\(run.inputDigest)/" + reply.text)
    }

    static func seal(_ source: Source, call: UUID, origin: UUID, text: String) -> String {
        DocumentFrame.digest("\(source.user)/\(source.reply)/\(source.revision)/\(source.stamp)/\(call)/\(origin)/" + text)
    }
}

extension ServerState {
    func liveDocument(_ pin: ContextRequest) throws -> WorkingDocument {
        guard WorkingDocument.authorized(pin), let run = runs.first(where: { $0.id == pin.taskID }),
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID }),
              let model = replyProfile(for: run), includesOriginal(pin.origin, through: pin.cutoff),
              context.forgotten[pin.origin] == nil else { throw ObsoleteAttempt() }
        try validateRequest(run, model: model)
        let origin = try run.acceptedInput(in: chat, request: pin)
        let history = ChatHistory(self, chat: chat, before: origin.index, work: run, local: model.kind.isLocal)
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
