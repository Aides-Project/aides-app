import AidesCore
import Foundation

/// Queries the authoritative rows. There is no separate text index to retain a
/// forgotten note or to project another device's temporary reply.
struct MemoryWorkspaceAdapter: WorkspaceSearchAdapter {
    let kinds: Set<WorkspaceSourceKind> = [.memory, .message]

    private struct Owner: Encodable {
        let area: UUID?
        let project: UUID?
        let chat: UUID?

        init?(_ scope: ContextScope, state: ServerState) {
            switch scope {
            case .global:
                area = nil
                project = nil
                chat = nil
            case .area(let id):
                guard state.app.areas.contains(where: { $0.id == id }) else { return nil }
                area = id
                project = nil
                chat = nil
            case .project(let id):
                guard let object = state.app.projects.first(where: { $0.id == id }),
                      object.areaID == nil || state.app.areas.contains(where: { $0.id == object.areaID })
                else { return nil }
                area = object.areaID
                project = id
                chat = nil
            case .chat(let id):
                guard let object = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
                      let resolved = try? state.resolve(object) else { return nil }
                area = resolved.areaID
                project = resolved.projectID
                chat = resolved.chatID
            }
        }
    }

    private struct Entry {
        let source: WorkspaceSource
        let title: String
        let text: String
    }

    private var unavailable: StorageError { StorageError("The saved source is unavailable. Search again.") }

    /// The legacy local-only picker also accepts imports without a Run.
    /// That exception requires a complete pair and cannot grant workspace lookup.
    static func canReference(_ id: UUID, in state: ServerState) -> Bool {
        guard let chat = state.app.chats.first(where: { $0.messages.contains { $0.id == id } }),
              chat.archivedAt == nil, let scope = try? state.resolve(chat),
              let position = chat.messages.firstIndex(where: { $0.id == id }) else { return false }
        let index = chat.messages[position].role == .assistant ? position - 1 : position
        guard index >= 0, index + 1 < chat.messages.count else { return false }
        let user = chat.messages[index], reply = chat.messages[index + 1]
        if let run = state.runs.first(where: { $0.inputMessageID == user.id || $0.id == reply.id }) {
            return Self().pair(run, chat: chat, index: index, scope: scope, state: state, access: nil) != nil
        }
        guard user.role == .user, reply.role == .assistant, !state.legacy.blockedChats.contains(chat.id),
              state.context.requests[reply.id] == nil else { return false }
        for message in [user, reply] {
            let key = message.id
            guard !state.legacy.blockedIDs.contains(key), state.context.traces[key] == nil,
                  state.context.mail[key] == nil else { return false }
            guard message.privateReplyExpiry == nil, message.attachments?.isEmpty != false,
                  message.notificationKind == nil else { return false }
            guard CloudBoundary.classify(message.text) != .credential else { return false }
        }
        return true
    }

    // Distinct from a chat-wide grant. The signed locator includes its
    // exact role, version and ID, unlike the digest shared by a pair.
    static func selectedKey(_ source: WorkspaceSource) -> String { "chat/selected/\(source.id)" }

    private struct AutomaticGrant: Encodable {
        let path: [ContextScope]
        let epochs: [UUID?]
    }

    // Only the original path matters. Old path-only grants remain valid
    // until the first change to one of its automatic-memory settings.
    private func automaticStamp(_ path: [ContextScope], in state: ServerState) throws -> String? {
        if let disabled = state.disabledMemory, !disabled.isDisjoint(with: path) { return nil }
        guard let epochs = state.automaticEpochs, path.contains(where: { epochs[$0] != nil }) else {
            return try TaskBasis.fingerprint(path)
        }
        return try TaskBasis.fingerprint(AutomaticGrant(path: path, epochs: path.map { epochs[$0] }))
    }

    // Messages are append-only. Completion revisions are assigned by the
    // host, so admission need not load, hash or persist every conversation.
    func freeze(in state: ServerState) throws -> [String: String] {
        var grants = ["cutoff": String(state.app.revision)]
        for chat in state.app.chats where chat.archivedAt == nil {
            guard let scope = try? state.resolve(chat) else { continue }
            grants["chat/\(chat.id)"] = try automaticStamp(scope.path, in: state)
        }
        for note in state.context.notes.values where note.availableForRead(through: state.app.revision) {
            guard let owner = Owner(note.scope, state: state) else { continue }
            grants["note/\(note.id)"] = try noteStamp(note, owner)
        }
        return grants
    }

    private func noteStamp(_ note: ContextNote, _ owner: Owner) throws -> String {
        try TaskBasis.fingerprint([TaskBasis.fingerprint(note), TaskBasis.fingerprint(owner)])
    }

    func allows(_ source: WorkspaceSource, frozen: [String: String], in state: ServerState) -> Bool {
        guard let value = frozen["cutoff"], let cutoff = Int(value), source.workspace == state.workspaceID else {
            return false
        }
        switch source.kind {
        case .memory:
            guard let note = state.context.notes[source.id], note.availableForRead(through: cutoff),
                  let expected = frozen["note/\(source.id)"] else { return false }
            return expected == source.fingerprint
        case .message:
            guard source.version <= cutoff, let id = source.chat else { return false }
            if frozen["browse"] != nil && frozen["reviewed/\(source.id)"] != id.uuidString { return false }
            if !source.signature.isEmpty, let selected = frozen[Self.selectedKey(source)],
               selected == (try? TaskBasis.fingerprint(source)) { return true }
            guard let expected = frozen["chat/\(id)"] else { return false }
            let scope = ResolvedScope(workspaceID: source.workspace, areaID: source.area, projectID: source.project,
                                      chatID: id, revision: 0)
            return expected == (try? automaticStamp(scope.path, in: state))
        default: return false
        }
    }

    private func permits(_ source: WorkspaceSource, _ access: WorkspaceReadAccess) -> Bool {
        guard access.includes(source.kind, area: source.area), access.local || !source.localOnly else { return false }
        guard let request = access.request else { return true }
        guard let frozen = access.frozen, request.scope.workspaceID == source.workspace,
              request.deviceID == access.device, allows(source, frozen: frozen, in: access.state) else { return false }
        if source.kind == .memory {
            return (access.state.context.notes[source.id]?.revision ?? .max) <= request.cutoff
        }
        return source.version <= request.cutoff
    }

    private func noteEntry(_ note: ContextNote, state: ServerState, origin: ResolvedScope?) throws -> Entry? {
        guard let workspace = state.workspaceID, note.availableForRead(through: state.app.revision),
              let owner = Owner(note.scope, state: state) else { return nil }
        if let source = note.source {
            guard origin?.path.contains(note.scope) == true,
                  !note.automatic || (state.context.forgotten[source] == nil &&
                    state.includesOriginal(source, through: state.app.revision)) else { return nil }
        }
        let title = note.topic.isEmpty ? "Saved fact" : note.topic
        let visibility: CloudBoundary.Level = note.eligible && note.source == nil ? .ordinary : .localOnly
        let level = max(visibility, note.modelContentLevel)
        guard level != .credential else { return nil }
        let source = WorkspaceSource(workspace: workspace, area: owner.area, project: owner.project, chat: owner.chat,
            kind: .memory, id: note.id, version: note.version, fingerprint: try noteStamp(note, owner),
            generation: note.generation, localOnly: level != .ordinary)
        // Standing defaults become plain reference data outside their normal path.
        return Entry(source: source, title: title, text: note.value)
    }

    private struct Pair {
        let user: Message
        let reply: Message
        let revision: Int
        let localOnly: Bool
    }

    /// Neither side of a restricted turn is independently shareable. Use the
    /// Run to identify the pair, never proximity or the visible title alone.
    private func pair(_ run: Run, chat: Chat, index: Int, scope: ResolvedScope,
                      state: ServerState, access: WorkspaceReadAccess?) -> Pair? {
        guard run.status == .completed, run.chatID == chat.id, run.handoffID == nil,
              chat.messages.indices.contains(index + 1), let trace = state.context.traces[run.id],
              let end = trace.completedAtRevision, end <= state.app.revision, !trace.restricted,
              trace.localHistory == nil, trace.localMemory == nil,
              state.context.mail[run.id] == nil, state.pendingChatAttachments?[run.id] == nil else { return nil }
        let user = chat.messages[index], reply = chat.messages[index + 1]
        guard run.matches(user), reply.id == run.id, reply.role == .assistant,
              user.notificationKind == nil, reply.notificationKind == nil,
              user.attachments?.isEmpty != false, reply.attachments?.isEmpty != false,
              user.privateReplyExpiry == nil, reply.privateReplyExpiry == nil else { return nil }
        let prior = state.context.requests[run.id]
        guard run.authority == Run.Authority(prior), prior?.sensitiveReply == nil,
              prior?.basis?.attachmentDigest == nil, prior?.projectWork == nil else { return nil }
        if let prior {
            guard prior.taskID == run.id, prior.origin == user.id,
                  prior.scope.workspaceID == scope.workspaceID, prior.scope.path == scope.path else { return nil }
        }
        let cloud = run.approvedCloud && prior?.basis?.approvedCloud == true && prior?.connectionID != nil
        if let access {
            if let request = access.request {
                guard end <= request.cutoff else { return nil }
                if run.chatID == request.scope.chatID {
                    // An excluded pair can establish a separately confirmed
                    // local note's provenance. Both message projections check
                    // visibility independently and can never return this pair.
                    if !access.local || state.includesOriginal(user.id, through: request.cutoff) {
                        guard state.canReplay(run, for: request, local: access.local) else { return nil }
                    } else {
                        guard scope.workspaceID == request.scope.workspaceID,
                              scope.path == request.scope.path else { return nil }
                    }
                } else if !access.local {
                    // A cross-chat reference is never a history replay. Retain
                    // the original recipient ceiling without spoofing a scope.
                    guard cloud, run.modelID == request.modelID, prior?.connectionID == request.connectionID,
                          run.cloudCredentialRevision == request.credentialRevision,
                          prior?.basis?.target == request.basis?.target,
                          prior?.basis?.method == request.basis?.method else { return nil }
                }
            } else {
                for message in [user, reply] {
                    let visible = state.projectedMessage(message, chatID: chat.id, deviceID: access.device)
                    guard visible.privateReplyExpiry == nil, visible.text == message.text else { return nil }
                }
            }
        }
        // The original checks above decide access. Only the field-free
        // classifications below are pure, keyed by the exact UTF-8 bytes.
        if CurrentChatPositions.current != nil, cloud,
           HistoryClassification.level(chat.title) == .ordinary,
           HistoryClassification.level(user.text) == .ordinary,
           HistoryClassification.level(reply.text) == .ordinary {
            return Pair(user: user, reply: reply, revision: end, localOnly: false)
        }
        var level = CloudBoundary.classify(chat.title, inherited: cloud ? .ordinary : .localOnly)
        level = CloudBoundary.classify(user.text, inherited: level)
        level = CloudBoundary.classify(reply.text, inherited: level)
        guard level != .credential else { return nil }
        return Pair(user: user, reply: reply, revision: end, localOnly: level != .ordinary)
    }

    // Only an existing, replayable same-chat pair. This cannot use a
    // per-message selection to restore automatic access to the rest of a chat.
    func permitsRecall(_ run: Run, in chat: Chat, at index: Int, state: ServerState,
                       request: ContextRequest, frozen: [String: String]) -> Bool {
        guard let previous = state.context.requests[run.id], previous.basisVersion == 1,
              previous.basis?.approvedCloud == true, previous.queuedAfter == nil,
              state.canReplay(run, for: request, local: false),
              let pair = pair(run, chat: chat, index: index, scope: request.scope, state: state, access: nil),
              !pair.localOnly, pair.revision <= request.historyEnd, pair.revision <= request.cutoff,
              state.context.forgotten[pair.user.id] == nil, state.context.forgotten[pair.reply.id] == nil,
              let entry = try? messageEntry(pair.user, pair: pair, chat: chat, showTitle: false,
                                            scope: request.scope, state: state) else { return false }
        return allows(entry.source, frozen: frozen, in: state)
    }

    // The title can be derived from the opening. A missing naming receipt
    // does not prove a manual rename, and restoring the original message
    // does not regenerate its derivatives. Leave the visible chat alone.
    private func permitsTitle(_ chat: Chat, in state: ServerState) -> Bool {
        guard let first = chat.messages.first(where: { $0.role == .user }) else { return false }
        return state.contextVisibility?[first.id] == nil && state.context.forgotten[first.id] == nil
    }

    /// Review only the requested, locally visible interval. No other
    /// conversation, surrounding titles or unselected messages are returned.
    func reviewedSources(_ interval: ReviewedInterval, device: UUID,
                         state: ServerState) throws -> [WorkspaceSource] {
        try state.requirePairedDevice(device)
        let route = interval.route
        guard route.available(in: state.app),
              let profile = state.app.models.first(where: { $0.id == route.modelID }),
              let chat = state.app.chats.first(where: { $0.id == interval.chat }),
              let start = CurrentChatPositions.start(interval, in: chat) else { throw unavailable }
        let scope = try state.resolve(chat)
        let auth = try WorkspaceSourceAuth(state)
        let copies = CurrentChatPositions.copies(in: chat, state: state)
        let legacy = copies == nil ? state.excludedLegacyCopies(in: chat) : []
        let showTitle = permitsTitle(chat, in: state)
        var sources = [WorkspaceSource]()
        for i in stride(from: start, to: start + interval.ids.count, by: 2) {
            let runs = CurrentChatPositions.replies(state, id: chat.messages[i + 1].id)
            guard let run = runs.first(where: { $0.id == chat.messages[i + 1].id }),
                  let prior = state.context.requests[run.id], prior.basisVersion == 1,
                  prior.steeredReplyID == nil, prior.queuedAfter == nil, !prior.usesPreferredName,
                  prior.followUps?.contains(where: { $0.display.mode == .steer && !$0.hostProgressOnly }) != true,
                  run.modelID == route.modelID, run.cloudCredentialRevision == route.credentialRevision,
                  prior.connectionID == route.connectionID, prior.basis?.method == route.method,
                  prior.basis?.target.sameHistoryRecipient(as: TaskBasis.Model(profile)) == true,
                  let pair = pair(run, chat: chat, index: i, scope: scope, state: state, access: nil),
                  !pair.localOnly, state.includesOriginal(pair.user.id, through: state.app.revision),
                  copies?.permits(pair.reply.id) ?? state.permitsEcho(pair.reply.id, legacy: legacy)
            else { throw unavailable }
            for message in [pair.user, pair.reply] {
                let visible = state.projectedMessage(message, chatID: chat.id, deviceID: device)
                guard visible.text.utf8.elementsEqual(message.text.utf8),
                      state.context.forgotten[message.id] == nil else { throw unavailable }
                let entry = try messageEntry(message, pair: pair, chat: chat, showTitle: showTitle,
                                             scope: scope, state: state)
                var address = entry.source
                if interval.shortSelection || interval.confirmedStart == true { address.intervalOnly = true }
                if interval.confirmedStart == true, sources.isEmpty {
                    // Use the authoritative chat, never an eligible or fitted
                    // subset. Recomputed at admission and each dependency check.
                    guard start == 0, i == 0, message.role == .user, chat.messages.first?.id == message.id
                    else { throw unavailable }
                    address.confirmedChatStart = true
                }
                sources.append(try auth.issue(address))
            }
        }
        return sources
    }

    /// Reconstruct the same display-only title as a message search hit.
    /// The signed locator still binds the original title and withholding flag.
    func researchTitle(_ chat: Chat, in state: ServerState) -> String {
        guard permitsTitle(chat, in: state) else { return "Chat" }
        var name = ""
        for character in chat.title.prefix(120) {
            guard name.utf8.count + character.utf8.count <= 256 else { break }
            name.append(character)
        }
        return name
    }

    private func messageEntry(_ message: Message, pair: Pair, chat: Chat, showTitle: Bool,
                              scope: ResolvedScope, state: ServerState) throws -> Entry {
        var fields = [chat.title, pair.user.id.uuidString, pair.user.text, pair.reply.id.uuidString, pair.reply.text]
        if let revision = state.contextVisibility?[pair.user.id] { fields.append(String(revision)) }
        // Invalidate already fitted directories containing the old title.
        if !showTitle { fields.append("withheld-title") }
        let digest = try TaskBasis.fingerprint(fields)
        let source = WorkspaceSource(workspace: scope.workspaceID, area: scope.areaID, project: scope.projectID,
            chat: chat.id, kind: .message, id: message.id, version: pair.revision, position: message.role.rawValue,
            fingerprint: digest, localOnly: pair.localOnly)
        return Entry(source: source, title: showTitle ? chat.title : "Chat", text: message.text)
    }

    func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates {
        let state = access.state
        try state.requirePairedDevice(access.device)
        guard state.workspaceID == access.scope.workspaceID else { throw unavailable }
        var results = WorkspaceCandidates()
        func append(_ entry: Entry, pairedScore: Int? = nil) {
            guard permits(entry.source, access) else { return }
            let score = pairedScore ?? ContextBuilder.score(query, in: entry.source.kind == .memory
                ? entry.title + " " + entry.text : entry.text)
            guard score > 0 else { return }
            let match = entry.text.range(of: query, options: .caseInsensitive)?.lowerBound ?? entry.text.startIndex
            let start = entry.text.index(match, offsetBy: -72, limitedBy: entry.text.startIndex) ?? entry.text.startIndex
            results.hits.append(.init(source: entry.source, title: String(entry.title.prefix(120)),
                excerpt: String(entry.text[start...].prefix(240)), score: score))
        }

        var linked = [UUID: [ContextNote]]()
        if access.kind == nil || access.kind == .memory {
            for (id, note) in state.context.notes where id == note.id {
                try Task.checkCancellation()
                if let source = note.source {
                    linked[source, default: []].append(note)
                } else if let entry = try noteEntry(note, state: state, origin: nil) { append(entry) }
            }
        }
        guard !linked.isEmpty || access.kind == nil || access.kind == .message else { return results }
        var runs = [UUID: Int]()
        for (index, run) in state.runs.enumerated() where run.status == .completed {
            runs[run.id] = index
        }
        for chat in state.app.chats where chat.archivedAt == nil {
            guard let scope = try? state.resolve(chat) else { continue }
            let messages = access.includes(.message, area: scope.areaID) &&
                (access.request == nil || access.frozen?["chat/\(chat.id)"] != nil)
            guard messages || !linked.isEmpty else { continue }
            let excludedCopies = messages && access.research == nil ? state.excludedLegacyCopies(in: chat) : []
            let showTitle = messages && permitsTitle(chat, in: state)
            var visibleReplies = [UUID: Int]()
            for index in chat.messages.indices.dropLast() where chat.messages[index].role == .user {
                try Task.checkCancellation()
                let reply = chat.messages[index + 1]
                guard messages || linked[chat.messages[index].id] != nil || linked[reply.id] != nil,
                      let position = runs[reply.id],
                      access.research?.permits(state.runs[position], chat: chat, in: state) != false,
                      let turn = pair(state.runs[position], chat: chat,
                        index: index, scope: scope, state: state, access: access) else { continue }
                let visible = messages && state.includesOriginal(turn.user.id, through: access.request?.cutoff ?? state.app.revision)
                if access.research != nil {
                    // Filter before scoring, signing, counting or paginating. The
                    // sibling reply authenticates the pair but is never a hit.
                    guard visible, !turn.localOnly, HomeResearchReader.accepts(turn.user.text) else { continue }
                    append(try messageEntry(turn.user, pair: turn, chat: chat, showTitle: showTitle,
                                            scope: scope, state: state))
                    continue
                }
                if visible && state.permitsEcho(turn.reply.id, replayed: visibleReplies, legacy: excludedCopies) {
                    visibleReplies[turn.reply.id] = index
                }
                if access.conversationPairs {
                    // Never let a hidden sibling's match, rank, or existence
                    // affect discovery. Authorize both sides before scoring.
                    guard visible, visibleReplies[turn.reply.id] != nil,
                          access.local || !turn.localOnly, access.kind == .message,
                          access.request?.permitsWorkspaceDiscovery == true else { continue }
                    let sides = try [turn.user, turn.reply].map {
                        try messageEntry($0, pair: turn, chat: chat, showTitle: showTitle, scope: scope, state: state)
                    }
                    guard sides.allSatisfy({ permits($0.source, access) }) else { continue }
                    let score = query == "*" ? 1 : sides.map { ContextBuilder.score(query, in: $0.text) }.max() ?? 0
                    for entry in sides { append(entry, pairedScore: score) }
                    continue
                }
                for message in [turn.user, turn.reply] {
                    if visible, message.role == .user || visibleReplies[turn.reply.id] != nil {
                        append(try messageEntry(message, pair: turn, chat: chat, showTitle: showTitle,
                                                scope: scope, state: state))
                    }
                    for note in linked[message.id] ?? [] {
                        if let entry = try noteEntry(note, state: state, origin: scope) { append(entry) }
                    }
                }
            }
        }
        return results
    }

    private func resolve(_ source: WorkspaceSource, state: ServerState, access: WorkspaceReadAccess?) throws -> Entry {
        let note = source.kind == .memory ? state.context.notes[source.id] : nil
        var origin: ResolvedScope?
        var entry: Entry?
        if let id = source.kind == .message ? source.id : note?.source {
            let runs = CurrentChatPositions.runs(state, id: id)
            guard let run = runs.first(where: { $0.inputMessageID == id || $0.id == id }),
                  let chat = state.app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
                  let index = CurrentChatPositions.messages(chat, id: run.inputMessageID)
                    .firstIndex(where: { $0.id == run.inputMessageID }) else { throw unavailable }
            let scope = try state.resolve(chat)
            guard let turn = pair(run, chat: chat, index: index, scope: scope, state: state, access: access)
            else { throw unavailable }
            origin = scope
            if source.kind == .message {
                guard state.includesOriginal(turn.user.id, through: access?.request?.cutoff ?? state.app.revision),
                      id == turn.user.id || (CurrentChatPositions.copies(in: chat, state: state)?.permits(turn.reply.id)
                        ?? state.permitsEcho(turn.reply.id, legacy: state.excludedLegacyCopies(in: chat))) else {
                    throw unavailable
                }
                entry = try messageEntry(turn.user.id == id ? turn.user : turn.reply, pair: turn, chat: chat,
                                         showTitle: permitsTitle(chat, in: state), scope: scope, state: state)
            }
        }
        if let note { entry = try noteEntry(note, state: state, origin: origin) }
        // Restore the underlying message address only for comparison with
        // the live entry. Verification always uses the full signed locator.
        var address = source.unsigned
        if address.kind == .message {
            if address.confirmedChatStart != nil {
                guard address.intervalOnly == true, address.confirmedChatStart == true,
                      let origin = state.app.chats.first(where: { $0.id == address.chat }),
                      origin.messages.first?.role == .user, origin.messages.first?.id == address.id else { throw unavailable }
                address.confirmedChatStart = nil
            }
            address.intervalOnly = nil
        }
        guard let entry, entry.source == address else { throw unavailable }
        return entry
    }

    func validate(_ source: WorkspaceSource, in state: ServerState) throws {
        _ = try resolve(source, state: state, access: nil)
    }

    func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String {
        try access.state.requirePairedDevice(access.device)
        guard access.scope.workspaceID == source.workspace, permits(source, access) else { throw unavailable }
        return try resolve(source, state: access.state, access: access).text
    }
}

#if DEBUG
extension MemoryWorkspaceAdapter {
    // Test-only bridge to the ordinary message locator. No search, registry
    // entry, transport, new grant, or preview for other chats. Callers must
    // additionally bind their narrower, synthetic range before using this.
    func dialogueProbePair(in state: ServerState, request: ContextRequest, chat: Chat,
                           at index: Int, run: Run) throws -> [WorkspaceSource] {
        guard request.basisVersion == 1, request.selection?.lookup == true,
              request.basis?.scopedRecall == true, request.basis?.sourceLimits?.chat != false, request.basis?.blocksDiscovery == false,
              request.scope.chatID == chat.id, request.scope.workspaceID == state.workspaceID,
              chat.archivedAt == nil, let frozen = request.basis?.workspaceRead?.frozen(for:self),
              frozen["chat/\(chat.id)"] != nil, index >= 0, index + 1 < chat.messages.count,
              permitsRecall(run, in:chat, at:index, state:state, request:request, frozen:frozen),
              let pair = pair(run, chat:chat, index:index, scope:request.scope, state:state, access:nil),
              state.permitsEcho(pair.reply.id, legacy:state.excludedLegacyCopies(in:chat)) else { throw unavailable }
        let signer = try WorkspaceSourceAuth(state)
        return try [pair.user,pair.reply].map { message in
            let visible = state.projectedMessage(message, chatID:chat.id, deviceID:request.deviceID)
            guard visible.privateReplyExpiry == nil, visible.text.utf8.elementsEqual(message.text.utf8)
            else { throw unavailable }
            let source = try messageEntry(message, pair:pair, chat:chat, showTitle:permitsTitle(chat,in:state),
                                          scope:request.scope, state:state).source
            let signed = try signer.issue(source)
            try state.validateWorkspaceSource(signed, for:request)
            return signed
        }
    }
}
#endif

#if DEBUG
extension MemoryWorkspaceAdapter {
    // A narrower test-only directory. One unavailable member suppresses
    // the entire chat, including its name and length. The caller supplies
    // only chat IDs independently selected in the synthetic fixture.
    func probeMessageAddresses(_ id: UUID, access: WorkspaceReadAccess) throws -> [WorkspaceSource] {
        let state = access.state
        guard !access.local, let pin = access.request, pin.selection?.lookup == true,
              access.research == nil, access.kind == .message,
              access.frozen?["chat/\(id)"] != nil, pin.scope.chatID != id,
              let chat = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
              !chat.messages.isEmpty, chat.messages.count.isMultiple(of:2),
              permitsTitle(chat,in:state) else { throw unavailable }
        let scope = try state.resolve(chat)
        let legacy = state.excludedLegacyCopies(in: chat)
        let signer = try WorkspaceSourceAuth(state)
        var result = [WorkspaceSource]()
        var previous = [UUID:Int]()
        for i in stride(from:0,to:chat.messages.count,by:2) {
            try Task.checkCancellation()
            guard let run = state.runs.first(where: { $0.id == chat.messages[i+1].id }),
                  let pair = pair(run,chat:chat,index:i,scope:scope,state:state,access:access),
                  !pair.localOnly, state.includesOriginal(pair.user.id, through:pin.cutoff),
                  state.permitsEcho(pair.reply.id,replayed:previous,legacy:legacy) else { throw unavailable }
            for message in [pair.user,pair.reply] {
                let visible = state.projectedMessage(message,chatID:id,deviceID:access.device)
                guard state.context.forgotten[message.id] == nil, visible.privateReplyExpiry == nil,
                      visible.text.utf8.elementsEqual(message.text.utf8) else { throw unavailable }
                let raw = try messageEntry(message,pair:pair,chat:chat,showTitle:true,scope:scope,state:state).source
                guard permits(raw,access) else { throw unavailable }
                let signed = try signer.issue(raw)
                try state.validateWorkspaceSource(signed,for:pin)
                result.append(signed)
            }
            previous[pair.reply.id] = i
        }
        return result
    }
}
#endif

extension MemoryWorkspaceAdapter {
    /// Freeze only selected message identities and their original scope
    /// epochs. No automatic notes, adjacent turns, or title-only grants.
    func freezeBrowse(_ grant: ChatBrowseGrant, in state: ServerState, revision: Int) throws -> [String:String] {
        guard grant.valid else { throw unavailable }
        var result = ["cutoff": String(revision), "browse": grant.id.uuidString]
        for chosen in grant.chats {
            guard let chat = state.app.chats.first(where: { $0.id == chosen.chat }),
                  ChatBrowseSelection(chat: chat, firstUser: chosen.firstUser, lastReply: chosen.lastReply,
                                      in: state.app) == chosen,
                  let lo = chat.messages.firstIndex(where: { $0.id == chosen.firstUser }),
                  let hi = chat.messages.firstIndex(where: { $0.id == chosen.lastReply }),
                  let stamp = try automaticStamp(state.resolve(chat).path, in: state)
            else { throw unavailable }
            result["chat/\(chat.id)"] = stamp
            for row in chat.messages[lo...hi] {
                guard state.context.forgotten[row.id] == nil,
                      state.includesOriginal(row.id, through: revision),
                      result.updateValue(chat.id.uuidString, forKey: "reviewed/\(row.id)") == nil
                else { throw unavailable }
            }
        }
        return result
    }

    func browseAddresses(_ chosen: ChatBrowseSelection, access: WorkspaceReadAccess) throws -> [WorkspaceSource] {
        let state = access.state
        let id = chosen.chat
        guard !access.local, let pin = access.request, pin.selection?.chatBrowse?.chats.contains(chosen) == true,
              access.research == nil, access.kind == .message,
              access.frozen?["chat/\(id)"] != nil,
              let chat = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
              let low = chat.messages.firstIndex(where: { $0.id == chosen.firstUser }),
              let high = chat.messages.firstIndex(where: { $0.id == chosen.lastReply }),
              high - low + 1 == chosen.turns * 2, permitsTitle(chat, in: state) else { throw unavailable }
        let scope = try state.resolve(chat)
        let legacy = state.excludedLegacyCopies(in: chat)
        let signer = try WorkspaceSourceAuth(state)
        var result = [WorkspaceSource]()
        var previous = [UUID:Int]()
        for i in stride(from:low,to:high,by:2) {
            try Task.checkCancellation()
            guard let run = state.runs.first(where: { $0.id == chat.messages[i+1].id }),
                  let pair = pair(run,chat:chat,index:i,scope:scope,state:state,access:access),
                  !pair.localOnly, state.includesOriginal(pair.user.id, through:pin.cutoff),
                  state.permitsEcho(pair.reply.id,replayed:previous,legacy:legacy) else { throw unavailable }
            for message in [pair.user,pair.reply] {
                let visible = state.projectedMessage(message,chatID:id,deviceID:access.device)
                guard message.text.utf8.count <= 20000, state.context.forgotten[message.id] == nil, visible.privateReplyExpiry == nil,
                      visible.text.utf8.elementsEqual(message.text.utf8) else { throw unavailable }
                let raw = try messageEntry(message,pair:pair,chat:chat,showTitle:true,scope:scope,state:state).source
                guard permits(raw,access) else { throw unavailable }
                let signed = try signer.issue(raw)
                try state.validateWorkspaceSource(signed,for:pin)
                result.append(signed)
            }
            previous[pair.reply.id] = i
        }
        return result
    }
}
