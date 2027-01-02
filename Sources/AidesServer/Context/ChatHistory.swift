import AidesCore
import AidesExecution
import Foundation

extension TurnSelection {
    // This selection can validate one previous numeric restriction. It
    // cannot send a prior conversation to the method or choose a binding.
    var pageLimitBinding: UUID? {
        guard let skill, lookup, approved.count == 1, let id = approved.first, id != skill,
              messageOnly != true, selectedOnly != true else { return nil }
        var method = self
        method.approved = []
        method.lookup = false
        return method.onlyPlanningMethod ? id : nil
    }

    // A method-only selection cannot open the rest of the reply history.
    var onlyPlanningMethod: Bool {
        guard let skill else { return false }
        return reference == nil && workspaceSources == nil && handoffChatID == nil && record == nil &&
            canvasSummary == nil && canvasRevision == nil && reportCanvas == nil && analysisConnector == nil &&
            analysisDocuments == nil && documents.isEmpty && (approved.isEmpty || approved == [skill]) &&
            !lookup && approvePreference != true && approveRecord != true && connectionID == nil
    }
}

struct ChatHistory {
    /// Only identifies the live view. This is never an independent read grant.
    struct SearchScope: Equatable, Sendable {
        let scope: ResolvedScope
        let task: UUID
        let attempt: UUID?
        let model: UUID
        let device: UUID
        let sequence: Int
        let paged: Bool
    }
    let searchScope: SearchScope?
    let order: [UUID: Int]
    let recent: [Message]
    let earlier: [Message]
    let restrictedIDs: Set<UUID>
    /// Checked only for this request. Never a local-memory or workspace grant.
    let documentPairs: Set<UUID>
    let previousUnavailable: Bool
    let recentSinceGap: Int?
    let localPairs: [UUID: LocalPair]
    // Kept only for reopening versioned source locators from older replies.
    private let sourcePairs: ArraySlice<[Message]>
    private let planningTail: [(Int, [Message])]
    var planningTurns: [[Message]] { planningTail.map(\.1) }

    /// A completed but unavailable turn ends automatic replay. Keep the
    /// original pools intact for independently authorized reads and citations.
    var automaticRecent: ArraySlice<Message> {
        recent.suffix(recentSinceGap ?? recent.count)
    }

    /// Only final-reply history can use the verified additions. Keep them
    /// out of excerpts, planning choices, source locators and raw messages.
    func replyText(_ message: Message) -> String {
        guard let pair = localPairs[message.id] else { return message.text }
        switch message.role {
        case .user: return pair.updatedUserText ?? message.text
        case .assistant, .system: return message.text
        }
    }

    /// Match persisted, structurally verifiable locations only. A former
    /// inference about a choice, topic or proposal cannot authorize a read.
    func taskSource(_ location: SourceLocation) -> (message: Message, choice: UUID?)? {
        guard let pair = localPairs[location.id], pair.revision == location.version,
              pair.updatedUserText == nil, sourcePairs.indices.contains(pair.slot) else { return nil }
        let turn = sourcePairs[pair.slot]
        guard turn.count == 2, turn[1].id == pair.reply else { return nil }
        let user = turn[0], reply = turn[1]
        if location.position == "task/pair" {
            guard reply.id == location.id, !pair.derived, !restrictedIDs.contains(reply.id),
                  reply.text.utf8.count <= 768, user.text.utf8.count <= 1024 else { return nil }
            return (reply, user.id)
        }
        guard user.id == location.id else { return nil }
        if location.position == "task" { return (user, nil) }
        if location.position == "task/origin" {
            guard !pair.derived, !restrictedIDs.contains(reply.id),
                  reply.text.utf8.count <= 768, user.text.utf8.count <= 512 else { return nil }
            return (user, reply.id)
        }
        guard pair.derived, location.position.hasPrefix("task/chars/") else { return nil }
        let locator = SourceLocation(user.id, version: location.version, position: String(location.position.dropFirst(5)))
        guard HistoryExcerpt(restoring: user, version: pair.revision, at: locator) != nil else { return nil }
        return (user, nil)
    }

    /// One entry per eligible pair, addressable by either original message.
    /// A single forward pass verifies parents before children. Never walk
    /// recursively from each candidate or copy its transitive ancestry.
    struct LocalPair: Sendable {
        let reply: UUID
        let slot: Int
        let revision: Int
        private let stamp: String
        let parents: [UUID: String]?
        let usesMemory: Bool
        let updatedUserText: String?
        var derived: Bool { parents != nil || usesMemory }

        init?(_ task: Run, user: Message, answer: Message, state: ServerState, request: ContextRequest, slot: Int) {
            self.slot = slot
            guard let pin = state.context.requests[task.id], let basis = pin.basis,
                  pin.needsNewApproval != true, pin.basisVersion == 1, pin.taskID == task.id, pin.modelID == task.modelID,
                  task.authority == .frozen(cutoff: pin.cutoff), task.handoffID == nil,
                  !task.approvedCloud, !basis.approvedCloud, basis.target.provider.isLocal,
                  basis.target == request.basis?.target, pin.connectionID == nil,
                  basis.target.id == task.modelID, basis.attachmentDigest == nil,
                  basis.reference == nil, task.operationSeal == nil, task.editSeal == nil,
                  pin.selection == nil, pin.projectWork == nil, pin.editIntent == nil,
                  pin.sensitiveReply == nil, pin.handoffDigest == nil, (pin.lookupCount ?? 0) == 0,
                  pin.deviceTurn?.action == nil, pin.deviceTurn?.target == nil, pin.deviceTurn?.clarify != true,
                  state.app.devices.contains(where: { $0.id == pin.deviceID }),
                  state.context.mail[task.id] == nil, state.pendingChatAttachments?[task.id] == nil,
                  answer.attachments?.isEmpty != false,
                  user.notificationKind == nil, answer.notificationKind == nil,
                  user.privateReplyExpiry == nil, answer.privateReplyExpiry == nil,
                  state.context.forgotten[user.id] == nil, state.context.forgotten[answer.id] == nil,
                  let trace = state.context.traces[task.id], !trace.approved,
                  trace.calls == 1 || (trace.calls > 1 && pin.steeredReplyID != nil && trace.localHistory != nil),
                  let end = trace.completedAtRevision, end > pin.cutoff else { return nil }
            if let final = pin.steeredReplyID {
                guard trace.restricted, trace.localHistory != nil, trace.localMemory == nil,
                      trace.sources.allSatisfy({ $0.kind == .history }),
                      let call = state.context.calls[final], call.taskID == task.id,
                      call.attemptID == pin.attemptID, call.purpose == .reply,
                      call.dispatchedAt != nil, call.receivedAt != nil, call.modelID == pin.modelID,
                      let items = pin.followUps,
                      let profile = state.app.models.first(where: { $0.id == pin.modelID }),
                      let route = ChatModelRoute(profile, in: state.app) else { return nil }
                let changes = items.filter { $0.display.mode == .steer && !$0.hostProgressOnly }
                guard !changes.isEmpty, changes.allSatisfy({ item in
                    let submission = ChatFollowUpRequest(workspaceID: pin.scope.workspaceID, chatID: task.chatID,
                        taskID: task.id, originMessageID: user.id, attemptID: item.display.attemptID,
                        requestID: item.requestID, mode: .steer, text: item.display.text,
                        expectedRoute: route, approveCloud: false)
                    return (try? TaskBasis.fingerprint(submission)) == item.digest &&
                    item.display.status == .applied && !item.legacyDelivery &&
                    state.context.forgotten[item.display.id] == nil &&
                    state.includesOriginal(item.display.id, through: request.cutoff) &&
                    item.cloudModel == nil &&
                    item.display.taskID == task.id && item.display.originMessageID == user.id &&
                    item.display.chatID == task.chatID &&
                    state.app.devices.contains(where: { $0.id == item.deviceID }) &&
                    CloudBoundary.classify(item.display.text) == .ordinary
                }) else { return nil }
                // Only complete, applied amendments are replayable. Legacy
                // split questions and private side receipts stay out of history.
                guard let text = try? ModelContext.priorUserText(user.text, updates: changes.map(\.display.text))
                else { return nil }
                updatedUserText = text
            } else {
                guard pin.followUps?.contains(where: { $0.display.mode == .steer && !$0.hostProgressOnly }) != true else { return nil }
                updatedUserText = nil
            }
            reply = task.id
            revision = end
            parents = trace.localHistory
            usesMemory = trace.localMemory != nil
            // A restored source is a new grant. Keep the original encoding
            // for pairs that have never been excluded.
            let floor = state.contextVisibility?[user.id].map { ":\($0)" } ?? ""
            let additions = updatedUserText.map { ":" + LocalImport.digest(Data($0.utf8)) } ?? ""
            stamp = LocalImport.digest(Data("\(pin.deviceID):\(user.id):\(task.inputDigest):\(end):\(answer.text)\(floor)\(additions)".utf8))
        }

        /// Bind the whole set to its child. If one edge goes missing, the
        /// remaining edges cannot independently authorize this response.
        static func links(_ replies: Set<UUID>, to child: UUID, in pairs: [UUID: Self],
                          cutoff: Int = .max) -> [UUID: String]? {
            guard !replies.isEmpty, replies.count <= 511 + 8, !replies.contains(child) else { return nil }
            let group = child.uuidString + replies.map(\.uuidString).sorted().joined()
            let tag = LocalImport.digest(Data(group.utf8))
            var result = [UUID: String]()
            for id in replies {
                guard let pair = pairs[id], pair.reply == id, pair.revision <= cutoff else { return nil }
                result[id] = LocalImport.digest(Data((tag + pair.stamp).utf8))
            }
            return result
        }
    }

    /// Recheck only a complete, contiguous suffix that is still ordinary
    /// dialogue. A missing pair, gap or newly restricted source
    /// requires the full walk. The same live checks run for every kept pair.
    private static func validationStart(_ ids: Set<UUID>?, in messages: ArraySlice<Message>,
                                        state: ServerState) -> Int {
        guard let ids, !ids.isEmpty, ids.count.isMultiple(of: 2) else { return 0 }
        let suffix = messages.suffix(ids.count)
        guard Set(suffix.map(\.id)) == ids else { return 0 }
        for (offset, message) in suffix.enumerated() {
            if offset.isMultiple(of: 2) {
                guard message.role == .user else { return 0 }
            } else {
                guard message.role == .assistant, state.context.traces[message.id]?.restricted == false,
                      let pin = state.context.requests[message.id], pin.steeredReplyID == nil,
                      pin.echoOrigins == nil, pin.echoDigest == nil,
                      pin.origin == messages[suffix.startIndex + offset - 1].id else { return 0 }
            }
        }
        return suffix.startIndex
    }

    init(_ state: ServerState, chat: Chat, before index: Int, work: Run, local: Bool,
         validatingRecent: Set<UUID>? = nil, viewingDevice: UUID? = nil) {
        let request = state.context.requests[work.id]
        if local, let request, request.scope.chatID == chat.id, request.taskID == work.id,
           request.permitsWorkspaceDiscovery, request.basis?.blocksDiscovery != true,
           !request.steering.noLookup, request.needsNewApproval != true {
            searchScope = SearchScope(scope: request.scope, task: work.id, attempt: request.attemptID,
                model: request.modelID, device: request.deviceID, sequence: request.steering.sequence,
                paged: request.permitsContinuedPlanning)
        } else {
            searchScope = nil
        }
        let prior = chat.messages.prefix(index)
        // A legacy adjacent-only grant must never reopen as ordinary history.
        let messages = request?.basis?.adjacentReplyDigest == nil && request?.basis?.blocksEarlierChat != true
            ? prior : prior.prefix(0)
        let replies = state.runs.filter { $0.chatID == chat.id }
        var byUser: [UUID: Run] = [:]
        for task in replies {
            byUser[task.inputMessageID] = task
        }
        let knownOrigins = Set(state.runs.map(\.inputMessageID)).union(state.legacy.blockedIDs)
        let taskIDs = Set(state.runs.map(\.id))
        var restricted = Set<UUID>()
        var verifiedDocuments = Set<UUID>()
        var scan = DocumentReplay.Scan()
        var pairs = [UUID: LocalPair]()
        let planningRequest = request.flatMap { pin in
            local && chat.archivedAt == nil && pin.scope.workspaceID == state.workspaceID &&
                pin.basisVersion == 1 && pin.basis?.target.provider.isLocal == true &&
                pin.sensitiveReply == nil && pin.projectWork == nil && pin.handoffDigest == nil &&
                pin.editIntent == nil && (pin.selection?.onlyPlanningMethod != false || pin.selection?.pageLimitBinding != nil) &&
                pin.basis?.attachmentDigest == nil &&
                pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil && pin.deviceTurn?.clarify != true &&
                state.app.devices.contains(where: { $0.id == pin.deviceID }) &&
                (try? state.resolve(chat))?.path == pin.scope.path ? pin : nil
        }
        let localRequest = planningRequest?.selection == nil ? planningRequest : nil
        var tail = [(Int, [Message])]()
        var positions = [UUID: Int]()
        var turns = [[Message]]()
        var start = 0
        var lastGap: Int?
        var queueGap = false
        var legacy: [Message] = []
        let excludedCopies = messages.isEmpty ? [] : state.excludedLegacyCopies(in: chat)
        let offset = Self.validationStart(validatingRecent, in: messages, state: state)
        for i in messages.indices.dropFirst(offset) where messages[i].role == .user {
            let user = messages[i]
            let included = state.includesOriginal(user.id, through: request?.cutoff ?? state.app.revision) &&
                (byUser[user.id].map { state.permitsEcho($0.id, replayed: positions, legacy: excludedCopies) } ?? true)
            let next = i + 1 < index ? messages[i + 1] : nil
            let before = turns.count
            defer {
                // A withdrawn item was never a turn. A cancelled, failed or
                // ineligible predecessor must not silently become an older answer.
                if let parent = request?.queuedAfter, let prior = byUser[user.id] {
                    let sibling = state.context.requests[prior.id]
                    if prior.id == parent || (sibling?.queuedAfter == parent && sibling?.queueHistoryRevision != nil) {
                        queueGap = turns.count == before
                    }
                }
                if index - i <= 6 && tail.last?.1.first?.id != user.id { tail.removeAll() }
                // Neither side of a gap may supply a definition for the other.
                if turns.count == before || pairs[user.id] == nil {
                    start = turns.count
                }
                // A different cloud recipient, credential revision or unfinished
                // attempt never belonged to this route. Filter those as before.
                // An exclusion or restricted pair still closes the cloud suffix.
                if turns.count == before, let request, let next, next.role == .assistant,
                   let trace = state.context.traces[next.id], local || trace.restricted || !included,
                   let end = trace.completedAtRevision, end <= request.historyEnd {
                    lastGap = turns.count
                }
            }
            // Exclude both sides of the exchange before ranking or truncation.
            guard included else { continue }
            let userLevel = HistoryClassification.level(user.text)
            let answerLevel = next.map { $0.role == .assistant ? HistoryClassification.level($0.text) : .ordinary } ?? .ordinary
            let level = max(userLevel, answerLevel)
            guard level != .credential, local || level == .ordinary else { continue }
            if let task = byUser[user.id] {
                guard task.status == .completed, let next, next.role == .assistant, next.id == task.id else { continue }
                guard user.attachments?.isEmpty != false, task.matches(user) else { continue }
                if let request {
                    let check = index - i <= 6 ? planningRequest : localRequest
                    let pair = level == .ordinary ? check.flatMap {
                        LocalPair(task, user: user, answer: next, state: state, request: $0, slot: before)
                    } : nil
                    let ordinary = state.context.requests[task.id]?.documentReplyCall == nil &&
                        state.canReplay(task, for: request, local: local, parents: pairs,
                                        candidate: localRequest == nil ? nil : pair)
                    if !ordinary {
                        guard level == .ordinary,
                              DocumentReplay.permits(task, user: user, answer: next, request: request,
                                  chat: chat, device: viewingDevice ?? request.deviceID, local: local,
                                  positions: positions, byUser: byUser, verified: verifiedDocuments, state: state,
                                  recipient: work, scan: &scan)
                        else { continue }
                        verifiedDocuments.insert(task.id)
                    }
                    if index - i <= 6, let pair, !pair.derived, state.context.traces[task.id]?.restricted == false {
                        if let last = tail.last, i == 0 || last.1.last?.id != messages[i - 1].id { tail.removeAll() }
                        tail.append((pair.revision, [user, next]))
                    }
                    if ordinary, let pair, localRequest != nil {
                        pairs[task.id] = pair
                        pairs[user.id] = pair
                    }
                } else {
                    // Pre-context pending work cannot acquire restricted history.
                    guard state.context.traces[task.id]?.restricted != true,
                          local || (task.approvedCloud && task.modelID == work.modelID &&
                              task.cloudCredentialRevision == work.cloudCredentialRevision &&
                              state.context.requests[task.id]?.connectionID == nil) else { continue }
                }
                if state.context.traces[task.id]?.restricted == true {
                    restricted.insert(task.id)
                    restricted.insert(user.id)
                }
                turns.append([user, next])
            } else if local && !state.legacy.blockedChats.contains(chat.id) && !knownOrigins.contains(user.id) && user.attachments?.isEmpty != false {
                // Older imports have no work IDs. Never use these for cloud replay.
                if let next, next.role == .assistant, !taskIDs.contains(next.id) {
                    // A missing Run must not turn a known response into an import.
                    guard state.context.requests[next.id] == nil, state.context.traces[next.id] == nil else { continue }
                    turns.append([user, next])
                } else { legacy.append(user) }
            }
            positions[user.id] = i
            if let next, next.role == .assistant, turns.count > before { positions[next.id] = i + 1 }
        }
        if request?.selection?.pageLimitBinding != nil {
            // No assistant or nonadjacent candidate is eligible in this mode.
            if let last = tail.last, last.1.last?.id == messages.last?.id, let user = last.1.first {
                planningTail = [(last.0, [user])]
            } else { planningTail = [] }
        } else {
            planningTail = tail.last?.1.last?.id == messages.last?.id ? tail : []
        }
        order = positions
        var cost = 0
        var count = 0
        for pair in turns.reversed() {
            let size = pair.reduce(0) { $0 + $1.text.utf8.count }
            if !local && count >= 6 || local && count >= 4 && cost + size > 24_000 { break }
            if count >= 511 { break }
            count += 1
            cost += size
        }
        restrictedIDs = restricted
        documentPairs = verifiedDocuments
        if queueGap {
            previousUnavailable = true
            lastGap = turns.count
        } else if let request, let last = messages.last, last.role == .assistant,
           let trace = state.context.traces[last.id],
           trace.restricted || (messages.count >= 2 &&
             !state.includesOriginal(messages[messages.count - 2].id, through: request.cutoff)) ||
             !state.permitsEcho(last.id, replayed: positions, legacy: excludedCopies),
           let end = trace.completedAtRevision, end <= request.historyEnd {
            previousUnavailable = turns.last?.last?.id != last.id
        } else {
            previousUnavailable = false
        }
        recentSinceGap = lastGap.map { min(count, turns.count - $0) * 2 }
        localPairs = pairs
        sourcePairs = localRequest == nil ? [] : turns[start...].suffix(128)
        recent = turns.suffix(count).flatMap { $0 }
        // A gap can leave eligible originals in the nominal recent window
        // but outside the automatic suffix. Only a signed search may find
        // those originals. Keep the original eligibility and pair checks.
        let visiblePairs = request?.permitsWorkspaceDiscovery == true ? (recentSinceGap.map { $0 / 2 } ?? count) : count
        let eligible: [Message] = local ? legacy.filter { state.context.forgotten[$0.id] == nil } + turns.dropLast(visiblePairs).filter { pair in
            guard let answer = pair.last, !pair.contains(where: { state.context.forgotten[$0.id] != nil }) else { return false }
            return pairs[answer.id]?.derived != true
        }.flatMap { $0 } : []
        // Imported single messages can sit between pairs. Keep the original
        // sequence when a directory page crosses one of those boundaries.
        earlier = legacy.isEmpty ? eligible : eligible.sorted { positions[$0.id, default: 0] < positions[$1.id, default: 0] }
    }

    /// Only ordinary committed originals in the uninterrupted recent tail.
    /// A planner cannot promote imports, derived turns or a withdrawn grant.
    func planningRevision(_ id: UUID) -> Int? {
        planningTail.first { $0.1.contains(where: { $0.id == id }) }?.0
    }

    func planningMessage(_ id: UUID, revision: Int) -> Message? {
        guard !previousUnavailable, planningRevision(id) == revision else { return nil }
        return recent.suffix(6).first { $0.id == id }
    }

    func version(of message: Message) -> Int { localPairs[message.id]?.revision ?? 1 }

    /// Only an explicit search action supplies text here. Search the eligible
    /// older originals, with a stable newest-first limit and no inferred topics.
    func search(_ query: String) -> [Message] {
        searchPage(query, before: earlier.endIndex, excluding: nil, directory: false).messages
    }

    /// The continuation is a host-only index in this eligible array. The
    /// model only sees ranks among matches, never positions of hidden turns.
    func searchPage(_ query: String, before end: Int, excluding reference: UUID?, directory: Bool)
        -> (messages: [Message], next: Int?) {
        let match = HistoryQuery(query)
        let id = UUID(uuidString: query)
        let dated = query.utf8.count == 10 && query.contains("-")
        var page = [Message]()
        for i in earlier[..<end].indices.reversed() {
            let message = earlier[i]
            guard message.id != reference, !message.text.isEmpty,
                  directory || message.id == id || (dated && query == message.createdAt.ISO8601Format().prefix(10)) ||
                    match.score(message.text) > 0 else { continue }
            if page.count == 8 { return (page, i + 1) }
            page.append(message)
        }
        return (page, nil)
    }
}

struct StandingRequirement: ContextSource {
    let scope: ContextScope
    let id: UUID
    let revision: Int
    let text: String
    let eligible: Bool
    var expires: Date?
    func items(in resolved: ResolvedScope, purpose: ContextPurpose, budget: Int) throws -> [ContextItem] {
        guard purpose == .reply, resolved.path.contains(scope) else { return [] }
        let label: String
        switch scope {
        case .project: label = "Project default"
        case .area: label = "Area default"
        default: return []
        }
        return [.init(kind: .instruction, source: .init(id, version: revision), scope: scope,
                      label: label, text: text, required: true, localOnly: !eligible, expires: expires)]
    }
}

struct TurnSummary: Codable, Sendable {
    let chatID: UUID
    let user: UUID
    let reply: UUID
    let excerpt: String
    let revision: Int
}

extension ServerState {
    /// Consult the *completed* turn's dependencies. A local standing default
    /// cannot make an exchange replayable in the cloud or after replacement.
    func canReplay(_ task: Run, for request: ContextRequest, local: Bool,
                   parents: [UUID: ChatHistory.LocalPair] = [:], candidate: ChatHistory.LocalPair? = nil) -> Bool {
        guard task.chatID == request.scope.chatID, task.status == .completed,
              includesOriginal(task.inputMessageID, through: request.cutoff) else { return false }
        let prior = context.requests[task.id]
        guard prior?.usesPreferredName != true, prior?.needsNewApproval != true else { return false }
        let trace = context.traces[task.id]
        guard prior != nil || task.authority == .historic else { return false }
        if let prior {
            guard prior.scope.workspaceID == request.scope.workspaceID,
                  prior.scope.path == request.scope.path, prior.origin == task.inputMessageID,
                  let end = trace?.completedAtRevision, end <= request.historyEnd else { return false }
            if prior.steeredReplyID != nil || prior.followUps?.contains(where: {
                $0.display.mode == .steer && !$0.hostProgressOnly
            }) == true {
                guard local, candidate?.updatedUserText != nil else { return false }
            }
        } else if let end = trace?.completedAtRevision, end > request.cutoff {
            return false
        }
        if !local {
            guard let prior, prior.sensitiveReply == nil, let connection = request.connectionID,
                  task.approvedCloud, task.modelID == request.modelID,
                  task.cloudCredentialRevision == request.credentialRevision,
                  prior.connectionID == connection else { return false }
            if let basis = prior.basis {
                guard basis.approvedCloud, basis.target.sameHistoryRecipient(as: request.basis?.target),
                      basis.method == request.basis?.method else { return false }
            }
        }
        if trace?.localHistory != nil || trace?.localMemory != nil {
            // An old local fact or a follow-up derived from it did not bind
            // the current input policy. Its saved receipt remains visible,
            // but it cannot become a fresh grant to replay either side.
            guard trace?.restricted == true, prior?.basis?.selectionPolicy == AppState.currentInputPolicy,
                  request.basis?.selectionPolicy == AppState.currentInputPolicy else { return false }
        }
        guard let trace, trace.restricted else { return true }
        guard local, let prior else { return false }
        if let facts = trace.localMemory {
            guard !facts.isEmpty, candidate?.reply == task.id, prior.basis != nil, request.basis != nil,
                  facts == Set(trace.sources.compactMap { $0.kind == .memory ? $0.location.id : nil }) else { return false }
        } else if trace.sources.contains(where: { $0.kind == .memory }) { return false }
        if let links = trace.localHistory {
            guard candidate?.reply == task.id, trace.localReplayRevision == nil else { return false }
            if links.isEmpty {
                guard candidate?.updatedUserText != nil, trace.sources.isEmpty,
                      trace.localMemory == nil else { return false }
            } else {
                guard ChatHistory.LocalPair.links(Set(links.keys), to: task.id, in: parents,
                                                  cutoff: prior.historyEnd) == links else { return false }
            }
        } else {
            guard trace.localReplayRevision == prior.scope.revision else { return false }
        }
        guard let previous = prior.basis, let current = request.basis else {
            return trace.localHistory == nil && prior.scope == request.scope
        }
        guard trace.localHistory != nil || !trace.sources.isEmpty else { return false }
        return trace.sources.allSatisfy { source in
            if source.kind == .history, let links = trace.localHistory, let pair = parents[source.location.id] {
                return links[pair.reply] != nil
            }
            guard let note = context.notes[source.location.id], note.expires == nil,
                  note.version == source.location.version,
                  request.scope.path.contains(note.scope) else { return false }
            switch source.kind {
            case .instruction: guard note.type == .instruction else { return false }
            case .memory:
                // Both frozen grants must still contain the same ordinary,
                // directly saved fact. Never transfer this to a new target.
                guard candidate?.reply == task.id, note.reusableLocalFact else { return false }
            default: return false
            }
            return previous.allows(note) && current.allows(note)
        }
    }
}
