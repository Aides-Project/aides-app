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
    let order: [UUID: Int]
    let recent: [Message]
    let recalledGroup: Set<UUID>
    let earlier: [Message]
    let restrictedIDs: Set<UUID>
    // A projection only. Keep the unabridged catalog for explicit reads,
    // adjacency checks, source reopening and dependency validation.
    private let repetitions: Set<UUID>
    let omittedTurns: Set<UUID>
    let omittedCopies: Set<UUID>
    let unresolvedOmission: Bool
    let previousUnavailable: Bool
    let recentSinceGap: Int?
    let localPairs: [UUID: LocalPair]
    let taskTurns: ArraySlice<[Message]>
    // Shares storage with taskTurns. Only look up the exact mate of an
    // already selected reply, never enumerate it as another search pool.
    private let uninterrupted: ArraySlice<[Message]>

    /// A limited withdrawal can itself mark the topic boundary. Whether
    /// another boundary followed it does not depend on the length or text
    /// of the next exchange. This check cannot admit any additional pair.
    func currentTopic(follows slot: Int) -> Bool {
        keyed == nil && taskTurns.indices.contains(slot) && uninterrupted.startIndex == slot + 1
    }

    func inCurrentSegment(_ slot: Int) -> Bool { uninterrupted.indices.contains(slot) }

    func original(forSelectedReply id: UUID) -> Message? {
        guard let pair = localPairs[id], pair.reply == id,
              !pair.derived, pair.updatedUserText == nil, pair.updatedAssistantText == nil,
              !restrictedIDs.contains(id), uninterrupted.indices.contains(pair.slot) else { return nil }
        let turn = uninterrupted[pair.slot]
        guard turn.count == 2, turn[1].id == id,
              turn[1].text.utf8.count <= 768, turn[0].text.utf8.count <= 512,
              localPairs[turn[0].id]?.reply == id else { return nil }
        return turn[0]
    }
    // A local reply may need a short user correction even when the answer
    // to it depended on older evidence. Keep this view out of search tools.
    let revisionOriginals: [Message]
    let linkedProposal: (request: Message, answer: Message, decision: UUID)?
    /// Bounded exact-code matches among original user messages whose
    /// assistant reply depended on other sources. Never in the tool catalog.
    let keyed: KeyedHistory?
    private let planningTail: [(Int, [Message])]
    var planningTurns: [[Message]] { planningTail.map(\.1) }

    /// Only final-reply history can use the verified additions. Keep them
    /// out of excerpts, planning choices, source locators and raw messages.
    func replyText(_ message: Message) -> String {
        guard let pair = localPairs[message.id] else { return message.text }
        switch message.role {
        case .user: return pair.updatedUserText ?? message.text
        case .assistant: return pair.updatedAssistantText ?? message.text
        case .system: return message.text
        }
    }

    /// Older derived user corrections stay private to the final local reply.
    /// The history tools continue to see only their original catalog.
    func taskSource(_ location: SourceLocation) -> (message: Message, choice: UUID?)? {
        guard let pair = localPairs[location.id], pair.revision == location.version,
              pair.updatedUserText == nil else { return nil }
        if location.position == "task/beforeFile" {
            guard pair.reportSource != nil, let user = keyed?.beforeAttachment, user.id == location.id,
                  taskTurns.startIndex == pair.slot + 1, taskTurns.count <= TaskContext.nearbyTurns,
                  !taskTurns.contains(where: { localPairs[$0[0].id]?.updatedUserText != nil }) else { return nil }
            return (user, nil)
        }
        if location.position == "task/origin" {
            guard let user = original(forSelectedReply: pair.reply), user.id == location.id else { return nil }
            return (user, pair.reply)
        }
        if location.position == "task/revision" {
            guard let original = revisionOriginals.first(where: { $0.id == location.id }) else { return nil }
            return (original, nil)
        }
        if location.position == "task/proposal" {
            guard let link = linkedProposal, link.answer.id == location.id else { return nil }
            return (link.answer, link.decision)
        }
        if location.position == "task/key" {
            guard pair.derived, let user = keyed?.originals.first(where:{ $0.id == location.id }) else { return nil }
            return (user,nil)
        }
        guard let index = taskTurns.firstIndex(where: { $0.last?.id == pair.reply }),
              let original = taskTurns[index].first(where: { $0.id == location.id }) else { return nil }
        if location.position == "task/pair" {
            guard original.role == .assistant, !pair.derived, !restrictedIDs.contains(original.id),
                  original.text.utf8.count <= 768, taskTurns[index][0].text.utf8.count <= 1024 else { return nil }
            return (original, taskTurns[index][0].id)
        }
        if location.position == "task/menu" {
            guard original.role == .assistant, !pair.derived, index + 1 < taskTurns.endIndex,
                  TaskContext.adjacentResponse(original, reply: taskTurns[index + 1][0]),
                  original.text.split(whereSeparator: { $0.isNewline || "，,；;。".contains($0) }).count >= 3 else { return nil }
            return (original, taskTurns[index + 1][0].id)
        }
        if location.position != "task" {
            let locator = SourceLocation(location.id, version: location.version,
                                         position: String(location.position.dropFirst(5)))
            guard location.position.hasPrefix("task/"), original.role == .user, pair.derived,
                  HistoryExcerpt(restoring: original, version: pair.revision, at: locator) != nil else { return nil }
        }
        if original.role == .assistant {
            guard index + 1 < taskTurns.endIndex else { return nil }
            let next = taskTurns[index + 1][0]
            if !TaskContext.hasChoice(next.text) {
                guard let position = order[original.id], order[next.id] == position + 1,
                      let choice = localPairs[next.id], choice.updatedUserText == nil,
                      TaskContext.adjacentOrdinal(original, reply: next) else { return nil }
            }
            return (original, next.id)
        }
        return (original, nil)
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
        let reportSource: ReportSource?
        let updatedUserText: String?
        let updatedAssistantText: String?
        var derived: Bool { parents != nil || usesMemory }

        init?(_ task: Run, user: Message, answer: Message, state: ServerState, request: ContextRequest, slot: Int) {
            self.slot = slot
            guard let pin = state.context.requests[task.id], let basis = pin.basis,
                  pin.basisVersion == 1, pin.taskID == task.id, pin.modelID == task.modelID,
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
            var questionStamp = ""
            if let final = pin.steeredReplyID {
                guard trace.restricted, trace.localHistory != nil, trace.localMemory == nil,
                      trace.sources.allSatisfy({ $0.kind == .history }),
                      let call = state.context.calls[final], call.taskID == task.id,
                      call.attemptID == pin.attemptID, call.purpose == .reply,
                      call.dispatchedAt != nil, call.receivedAt != nil, call.modelID == pin.modelID,
                      let items = pin.followUps else { return nil }
                let changes = items.filter { $0.display.mode == .steer && !$0.hostProgressOnly }
                guard !changes.isEmpty, changes.allSatisfy({ item in
                    (item.display.status == .applied ||
                        (item.independentQuestion == true && item.display.status == .unapplied &&
                         item.display.answer == nil && item.sideReplyDigest == nil)) &&
                    (item.independentQuestion == true || (item.sideReplyID == nil &&
                         item.sideDispatchID == nil && item.sideReplyDigest == nil)) &&
                    (item.repeatsOriginal != true || (item.independentQuestion == true &&
                         item.repeatsRequirement(user, in: pin))) &&
                    item.cloudModel == nil &&
                    item.display.taskID == task.id && item.display.originMessageID == user.id &&
                    item.display.chatID == task.chatID &&
                    state.app.devices.contains(where: { $0.id == item.deviceID }) &&
                    CloudBoundary.classify(item.display.text) == .ordinary
                }) else { return nil }
                // A rejected side answer has no place in either role. Its
                // separate main-task clause may still have reached the reply.
                let applied = changes.filter { $0.display.status == .applied || $0.steeringText != nil }
                var updates = applied.map(\.display.text)
                var index = applied.firstIndex { $0.independentQuestion == true }
                if let combined = applied.first(where: { $0.questionDelivery == .combined }) {
                    guard index == nil, call.allowsCombinedQuestion == true,
                          pin.needsNewApproval != true, request.needsNewApproval != true,
                          combined.display.answer == nil, state.context.forgotten[combined.display.id] == nil,
                          state.includesOriginal(combined.display.id, through: request.cutoff)
                    else { return nil }
                }
                if let position = index {
                    let item = applied[position]
                    guard !applied.dropFirst(position + 1).contains(where: { $0.independentQuestion == true }),
                          pin.needsNewApproval != true, request.needsNewApproval != true,
                          let side = item.sideReplyID, side != final, item.sideDispatchID == side,
                          let record = state.context.calls[side], record.taskID == task.id,
                          record.modelID == pin.modelID, record.purpose == .reply,
                          record.dispatchedAt != nil, record.receivedAt != nil,
                          state.context.forgotten[side] == nil, state.context.forgotten[item.display.id] == nil,
                          state.includesOriginal(item.display.id, through: request.cutoff) else { return nil }
                    if item.display.status == .unapplied {
                        // Only the main request delivered after the rejected
                        // answer could use this amendment. Recheck the exact
                        // submission rather than trusting a parsed fragment.
                        guard item.display.continued == true, item.questionText != nil,
                              let change = item.steeringText, record.attemptID == call.attemptID,
                              let received = record.receivedAt, let dispatched = call.dispatchedAt,
                              received <= dispatched, let profile = state.app.models.first(where: { $0.id == pin.modelID }),
                              let route = ChatModelRoute(profile, in: state.app) else { return nil }
                        let submission = ChatFollowUpRequest(workspaceID: pin.scope.workspaceID,
                            chatID: pin.scope.chatID, taskID: task.id, originMessageID: user.id,
                            attemptID: item.display.attemptID, requestID: item.requestID,
                            mode: .steer, text: item.display.text, expectedRoute: route, approveCloud: false)
                        guard (try? TaskBasis.fingerprint(submission)) == item.digest else { return nil }
                        updates[position] = change
                        index = nil
                        updatedAssistantText = nil
                    } else {
                        guard let digest = item.sideReplyDigest, (try? item.verifiedSideDigest()) == digest,
                              let response = item.display.answer, !response.isEmpty,
                              CloudBoundary.classify(response) == .ordinary,
                              let rendered = try? ModelContext.priorAssistantText(answer.text, sideAnswer: response)
                        else { return nil }
                        questionStamp = ":" + digest
                        updatedAssistantText = rendered
                    }
                } else {
                    updatedAssistantText = nil
                }
                // Preserve the full mixed message only with its verified answer.
                let change = index.map { applied[$0].steeringText != nil } ?? false
                guard let text = try? ModelContext.priorUserText(user.text,
                    updates: updates, sideQuestion: index, includesChange: change) else { return nil }
                updatedUserText = text
            } else {
                guard pin.followUps?.contains(where: { $0.display.mode == .steer && !$0.hostProgressOnly }) != true else { return nil }
                updatedUserText = nil
                updatedAssistantText = nil
            }
            reply = task.id
            revision = end
            parents = trace.localHistory
            usesMemory = trace.localMemory != nil
            reportSource = !trace.restricted && trace.sources.isEmpty && pin.queuedAfter == nil &&
                pin.steeredReplyID == nil ? ReportSource(pin) : nil
            // A restored source is a new grant. Keep the original encoding
            // for pairs that have never been excluded.
            let floor = state.contextVisibility?[user.id].map { ":\($0)" } ?? ""
            let additions = updatedUserText.map { ":" + LocalImport.digest(Data($0.utf8)) } ?? ""
            stamp = LocalImport.digest(Data("\(pin.deviceID):\(user.id):\(task.inputDigest):\(end):\(answer.text)\(floor)\(additions)\(questionStamp)".utf8))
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
         validatingRecent: Set<UUID>? = nil) {
        let omission = chat.messages.indices.contains(index) && chat.messages[index].id == work.inputMessageID
            ? TurnOmission(chat.messages[index].text) : nil
        self.init(state, chat: chat, before: index, work: work, local: local,
                  validatingRecent: validatingRecent, omission: omission)
    }

    private init(_ state: ServerState, chat: Chat, before index: Int, work: Run, local: Bool,
                 validatingRecent: Set<UUID>?, omission: TurnOmission?) {
        let request = state.context.requests[work.id]
        let prior = chat.messages.prefix(index)
        // Only a named exclusion needs an eligibility pass. Never consult
        // old messages to resolve a topic for a nonlocal recipient.
        let allowed = local && omission?.needsTopic == true && request?.basis?.blocksEarlierChat != true
            ? ChatHistory(state, chat: chat, before: index, work: work, local: true,
                          validatingRecent: nil, omission: nil) : nil
        let denied = omission?.resolve(prior, allowed: allowed)
        let omittedTurns = denied ?? []
        self.omittedTurns = omittedTurns
        unresolvedOmission = omission != nil && denied == nil
        // Check the physical boundary before filtering. Never slide back
        // over an unavailable last pair or expose an older search pool.
        let adjacent = request?.basis?.adjacentReplyDigest
        let bounded = local && adjacent != nil && omission == nil && index >= 2 &&
            chat.messages.indices.contains(index) && chat.messages[index].id == request?.origin &&
            request?.adjacentDigest(in: chat, state: state) == adjacent
        let messages = bounded || (adjacent == nil && request?.basis?.blocksEarlierChat != true && !unresolvedOmission)
            ? prior : prior.prefix(0)
        let replies = state.runs.filter { $0.chatID == chat.id }
        var byUser: [UUID: Run] = [:]
        for task in replies {
            byUser[task.inputMessageID] = task
        }
        let knownOrigins = Set(state.runs.map(\.inputMessageID)).union(state.legacy.blockedIDs)
        let taskIDs = Set(state.runs.map(\.id))
        var restricted = Set<UUID>()
        var repeats = Set<UUID>()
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
        var key: KeyedHistory?
        if localRequest != nil, chat.messages.indices.contains(index),
           chat.messages[index].id == work.inputMessageID, chat.messages[index].role == .user {
            key = KeyedHistory(chat.messages[index].text)
        }
        var tail = [(Int, [Message])]()
        var positions = [UUID: Int]()
        var turns = [[Message]]()
        var start = 0
        var topicStart = 0
        var lastGap: Int?
        var queueGap = false
        var legacy: [Message] = []
        let excludedCopies = messages.isEmpty ? [] : state.excludedLegacyCopies(in: chat, omitting: omittedTurns)
        let persistentCopies = omittedTurns.isEmpty || state.contextVisibility?.isEmpty != false ? [] : state.excludedLegacyCopies(in: chat)
        var copies = Set<UUID>()
        var withheldReplies = Set<UUID>()
        var withheldPositions = Set<Int>()
        var ordinal = 0
        // Validate copies from their parents even when fitting kept only a suffix.
        let offset = bounded ? index - 2 :
            (omission == nil ? Self.validationStart(validatingRecent, in: messages, state: state) : 0)
        for i in messages.indices.dropFirst(offset) where messages[i].role == .user {
            let user = messages[i]
            if !omittedTurns.isEmpty {
                ordinal += 1
                if omittedTurns.contains(user.id) {
                    withheldPositions.insert(ordinal)
                    if let id = byUser[user.id]?.id { withheldReplies.insert(id) }
                } else if let id = byUser[user.id]?.id {
                    let pin = state.context.requests[id]
                    let transformed = !withheldPositions.isEmpty && pin?.basis?.recall?.excludesHistory != true &&
                        TurnOmission.transformationSource(user.text).map(withheldPositions.contains) == true
                    if transformed || (excludedCopies.contains(id) && !persistentCopies.contains(id)) ||
                        pin?.echoOrigins.map({ !withheldReplies.isDisjoint(with: $0) }) == true ||
                        state.context.traces[id]?.localHistory.map({ !withheldReplies.isDisjoint(with: $0.keys) }) == true {
                        copies.insert(user.id)
                        withheldPositions.insert(ordinal)
                        withheldReplies.insert(id)
                    }
                }
            }
            // Do not backfill the cloud tail with an older exchange.
            let inWindow = local || omission == nil || i >= index - 12
            let included = inWindow && !omittedTurns.contains(user.id) && !copies.contains(user.id) &&
                state.includesOriginal(user.id, through: request?.cutoff ?? state.app.revision) &&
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
                    let file = included && user.attachments?.isEmpty == false && next?.role == .assistant &&
                        byUser[user.id]?.status == .completed && next?.id == byUser[user.id]?.id &&
                        next.flatMap { state.context.requests[$0.id]?.basis?.attachmentDigest } != nil
                    key?.gap(at: i + 2, attachment: file)
                } else if pairs[user.id]?.updatedUserText == nil {
                    key?.consider(user,at:i)
                    if key == nil, TaskContext.startsScope(user.text) { topicStart = turns.count }
                } else {
                    topicStart = turns.count
                }
                if turns.count == before, localRequest != nil || !local, let next, next.role == .assistant,
                   let trace = state.context.traces[next.id], trace.restricted || !included,
                   let end = trace.completedAtRevision, end <= (request?.historyEnd ?? -1) {
                    // Leave a genuine gap in task continuity. An explicit
                    // per-turn omission need not erase independent earlier
                    // pairs, but it cannot undo a persistent restriction.
                    let explicitGap = omission?.numbered == true && inWindow &&
                        omittedTurns.contains(user.id) && request?.queuedAfter == nil &&
                        byUser[user.id]?.status == .completed && byUser[user.id]?.id == next.id &&
                        state.permitsEcho(next.id, replayed:positions, legacy:persistentCopies)
                    if (!local && !explicitGap) || (!omittedTurns.contains(user.id) && !copies.contains(user.id)) ||
                        !state.includesOriginal(user.id, through: request?.cutoff ?? 0) || trace.restricted ||
                        persistentCopies.contains(next.id) {
                        lastGap = turns.count
                    }
                }
            }
            // Exclude both sides of the exchange before ranking or truncation.
            guard included else { continue }
            let userLevel = HistoryClassification.level(user.text)
            let answerLevel = next.map { $0.role == .assistant ? HistoryClassification.level($0.text) : .ordinary } ?? .ordinary
            let level = max(userLevel, answerLevel)
            guard level != .credential, local || (level == .ordinary && HistoryClassification.mayReuseUserInput(user.text)) else { continue }
            if let task = byUser[user.id] {
                guard task.status == .completed, let next, next.role == .assistant, next.id == task.id else { continue }
                guard user.attachments?.isEmpty != false, task.matches(user) else { continue }
                if let request {
                    let check = index - i <= 6 ? planningRequest : localRequest
                    let pair = level == .ordinary ? check.flatMap {
                        LocalPair(task, user: user, answer: next, state: state, request: $0, slot: before)
                    } : nil
                    guard state.canReplay(task, for: request, local: local, parents: pairs,
                                          candidate: localRequest == nil ? nil : pair) else { continue }
                    if index - i <= 6, let pair, !pair.derived, state.context.traces[task.id]?.restricted == false {
                        if let last = tail.last, i == 0 || last.1.last?.id != messages[i - 1].id { tail.removeAll() }
                        tail.append((pair.revision, [user, next]))
                    }
                    if let pair, localRequest != nil {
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
                } else if localRequest != nil, let prior = turns.last,
                          prior[0].text.utf8.elementsEqual(user.text.utf8),
                          prior[1].text.utf8.elementsEqual(next.text.utf8),
                          positions[prior[1].id] == i - 1, let source = pairs[next.id]?.reportSource,
                          source == pairs[prior[1].id]?.reportSource, Self.reportQuestion(user.text, repeatedPromptReply: next.text) {
                    // Both LocalPairs passed the same target, visibility and
                    // single-call checks. Never equate two distinct attempts
                    // by the wording of an error alone.
                    repeats.formUnion(prior.map(\.id))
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
        omittedCopies = copies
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
        repetitions = repeats
        if queueGap {
            previousUnavailable = true
            lastGap = turns.count
        } else if let request, let last = messages.last, last.role == .assistant,
           let trace = state.context.traces[last.id],
           trace.restricted || withheldReplies.contains(last.id) || (messages.count >= 2 &&
             !state.includesOriginal(messages[messages.count - 2].id, through: request.cutoff)) ||
             !state.permitsEcho(last.id, replayed: positions, legacy: excludedCopies),
           let end = trace.completedAtRevision, end <= request.historyEnd {
            previousUnavailable = turns.last?.last?.id != last.id
        } else {
            previousUnavailable = false
        }
        recentSinceGap = lastGap.map { min(count, turns.count - $0) * 2 }
        localPairs = pairs
        keyed = key
        taskTurns = localRequest == nil ? [] : turns[start...].suffix(TaskContext.limit)
        uninterrupted = localRequest == nil || key != nil ? [] : turns[max(start, topicStart)...]
        if taskTurns.count > TaskContext.nearbyTurns, !previousUnavailable, key == nil, chat.messages.indices.contains(index),
           chat.messages[index].id == work.inputMessageID, chat.messages[index].text.utf8.count <= 512 {
            revisionOriginals = Self.revisionOriginals(in: turns[start...].suffix(256), localPairs: pairs,
                                                        restricted: restricted, topicStart: topicStart,
                                                        question: chat.messages[index].text)
            linkedProposal = Self.proposal(for: chat.messages[index].text, originals: revisionOriginals,
                                           turns: uninterrupted, grants: pairs)
        } else {
            revisionOriginals = []
            linkedProposal = nil
        }
        if !local, omission == nil, !previousUnavailable, let request,
           let choice = SubscriptionRecall(request: request, state: state, chat: chat, index: index,
                                           turns: turns, order: positions, count: count, runs: byUser) {
            recent = choice.slots.sorted().flatMap { turns[$0] }
            recalledGroup = choice.originals
        } else {
            recent = turns.suffix(count).flatMap { $0 }
            recalledGroup = []
        }
        // Explicit reads never use the final reply's task-only exception.
        earlier = local ? legacy.filter { state.context.forgotten[$0.id] == nil } + turns.dropLast(count).filter { pair in
            guard let answer = pair.last, !pair.contains(where: { state.context.forgotten[$0.id] != nil }) else { return false }
            return pairs[answer.id]?.derived != true
        }.flatMap { $0 } : []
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

    // Repeated short headings on long submissions describe their form.
    // Keep the body searchable, and leave explicit recall and codes intact.
    func automaticSubject(_ query: String) -> String {
        guard !earlier.isEmpty, query.utf8.count > 512,
              let end = query.prefix(80).firstIndex(where:\.isNewline),
              end != query.startIndex, !query.contains(where: { "？?".contains($0) }) else { return query }
        let heading = String(query[...end])
        guard recent.suffix(4).filter({ $0.role == .user && $0.text.hasPrefix(heading) }).count == 2,
              !HistoryQuery(heading).hasIdentifier, !TaskContext.historical(query),
              !TaskContext.recalls(query), !TaskContext.continues(query) else { return query }
        return String(query[query.index(after:end)...])
    }

    /// Follow a small group of user revisions in the already checked suffix.
    /// A question alongside a correction is not itself a correction. Only
    /// compare declarative parts, but always cite the entire original turn.
    func relatedOriginals(_ question: String, at indices: [Int], anchors: [Int],
                          amendment: (String) -> Bool, selectedField: UUID?) -> [Message] {
        guard (2...5).contains(indices.count), !previousUnavailable, !TaskContext.historical(question),
              let end = question.firstIndex(where: { "?？".contains($0) }),
              let first = indices.first, let last = indices.last,
              taskTurns.indices.contains(first), taskTurns.indices.contains(last), first < last,
              last - first < 24, !taskTurns[first...last].contains(where:{ TaskContext.startsScope($0[0].text) })
        else { return [] }
        let subject = String(question[..<end])
        let query = HistoryQuery(subject)
        guard !query.hasIdentifier else { return [] }
        struct Original {
            let index: Int
            let user: Message
            let text: String
            let words: HistoryQuery
        }
        var input = [Original]()
        for i in indices {
            let user = taskTurns[i][0]
            guard user.text.utf8.count <= 512, let grant = localPairs[user.id], grant.updatedUserText == nil,
                  !grant.usesMemory, !restrictedIDs.contains(user.id) || grant.parents?.isEmpty == false
            else { return [] }
            let text = RecallPolicy.direct(user.text).replacingOccurrences(
                of:#"[^。？！.!?\n]*[？?]"#,with:" ",options:.regularExpression)
            input.append(.init(index:i,user:user,text:text,words:HistoryQuery(text)))
        }
        // An isolated shared word, or similar codes in two unrelated
        // messages, is not enough. Require corroboration by the originals.
        let coded = input.indices.filter { input[$0].words.hasIdentifier }
        guard !coded.isEmpty else { return [] }
        func sharesTopic(_ a: Int, _ b: Int) -> Bool {
            var words = [String]()
            _ = input[a].words.score(input[b].text, matches:&words)
            // Neither a repeated code nor a quantity identifies a topic
            // for a question that did not name the code.
            words.removeAll { $0.utf8.contains(where:{ (48...57).contains($0) }) }
            return words.count >= 2 || words.contains { $0.count >= 6 }
        }
        func han(_ text: String) -> Set<Character> {
            Set(text.filter { $0.unicodeScalars.first?.properties.isIdeographic == true })
        }
        // A numbered rollback can refer to one intervening revision in
        // another language. Require the two preceding versions to agree on
        // the subject with the retraction and the question. Only an explicit
        // further edit with a single replacement value can bridge them.
        if input.count >= 4, let undo = input.last, !undo.words.hasIdentifier,
           undo.text == undo.user.text, undo.text.lowercased().firstMatch(of:
            /[，,。.]\s*(?:撤销最后[一二两12]次(?:修改|改动)|undo (?:the )?last (?:one |two |[12] )?(?:revision|change)s?)[.。]?\s*$/) != nil {
            let preceding = input.count - 2
            let edit = input[preceding]
            let earlier = (preceding-2)..<preceding
            let answer = taskTurns[edit.index][1]
            if edit.index + 1 == undo.index, edit.text == edit.user.text, edit.text.utf8.count <= 240,
               let position = order[answer.id], order[undo.user.id] == position + 1,
               TaskContext.adjacentResponse(answer,reply:undo.user),
               sharesTopic(preceding,preceding+1) || han(edit.text).isEmpty != han(undo.text).isEmpty,
               selectedField == nil || earlier.contains(where:{ input[$0].user.id == selectedField }),
               earlier.allSatisfy({ input[$0].words.hasIdentifier && input[$0].text == input[$0].user.text &&
                   query.score(input[$0].text) >= 4 && sharesTopic($0,preceding+1) }),
               sharesTopic(preceding-2,preceding-1),
               let update = edit.text.lowercased().wholeMatch(of:
                /(?:(?:one more|another) (?:change|revision) [^.!?:]{1,96}[.:]\s*use|(?:再次|再)修改[^。！？：]{1,48}[。：]?\s*改用)\s*([a-z0-9-]{2,32})[.。]?/),
               HistoryQuery(String(update.output.1)).hasIdentifier {
                return input.suffix(4).map(\.user)
            }
        }
        guard selectedField == nil else { return [] }
        var related = Set<Int>()
        for i in coded {
            let item = input[i]
            let direct = anchors.contains(item.index) && query.score(item.text) > 0
            let common: Set<Character> = direct ? [] : han(item.text).intersection(han(subject))
            for j in input.indices where i != j && sharesTopic(i,j) {
                // A rephrased single Han noun gets no search score. Only
                // recover it with two independent query overlaps and the
                // same character in another strongly related statement.
                if direct || (input[j].words.hasIdentifier && (common.count >= 4 ||
                    (common.count >= 3 && !common.isDisjoint(with:han(input[j].text))))) {
                    related.formUnion([i,j])
                }
            }
        }
        for j in input.indices.dropFirst() {
            let prior = input[j-1], current = input[j]
            let answer = taskTurns[prior.index][1]
            guard prior.index + 1 == current.index, order[current.user.id] == order[answer.id].map({ $0+1 }),
                  (0...86400).contains(current.user.createdAt.timeIntervalSince(answer.createdAt)),
                  current.user.text.utf8.count <= 240 else { continue }
            // A quoted value has no force by itself. Reopen its original
            // only with an independently matched user response referring
            // to the surrounding (unquoted) description of that value.
            if anchors.contains(current.index), query.score(current.text) >= 4, sharesTopic(j-1,j),
               prior.text != prior.user.text, HistoryQuery(prior.user.text).hasIdentifier,
               TaskContext.adjacentResponse(answer, reply:current.user) {
                related.formUnion([j-1,j])
            }
            if related.contains(j-1), amendment(current.text) { related.insert(j) }
            // A clarification question about a new value can be answered
            // in the language of the initial request. Preserve the response
            // only when it points back explicitly and links to the original.
            if prior.words.hasIdentifier, !current.words.hasIdentifier, !restrictedIDs.contains(answer.id),
               answer.text.hasSuffix("?") || answer.text.hasSuffix("？"),
               current.text.range(of:#"[这那](?:项|个|次|份)|\b(?:this|that)\b"#,
                                  options:[.caseInsensitive,.regularExpression]) != nil,
               TaskContext.adjacentResponse(answer,reply:current.user),
               let anchor = coded.first(where:{ $0 < j-1 && anchors.contains(input[$0].index) &&
                    query.score(input[$0].text) >= 4 && input[$0].words.score(current.text) >= 4 }) {
                related.formUnion([anchor,j-1,j])
            }
        }
        return input.indices.compactMap { related.contains($0) ? input[$0].user : nil }
    }

    private func canGroupReports(_ query: String) -> Bool {
        query.utf8.count <= 2048 && UUID(uuidString: query) == nil &&
            !(query.utf8.count == 10 && query.contains("-")) && !TaskContext.historical(query) &&
            !TaskContext.recalls(query) && !TaskContext.dated(query) &&
            !query.contains(/(?:每次|逐次|每一条).{0,6}(?:回[复答]|答复)|(?i:\b(?:each|every) (?:reply|answer|response|report)\b)/)
    }

    func lowerPriorityEchoes(for question: String) -> Set<UUID> {
        guard !previousUnavailable, uninterrupted.count > 1, question.utf8.count <= 2048 else { return [] }
        let lower = noteEchoes(in: uninterrupted.suffix(TaskContext.limit), question: question)
        return !lower.isEmpty && canGroupReports(question) ? lower : []
    }

    private func redundant(for query: String) -> Set<UUID> {
        guard query.utf8.count <= 2048 else { return [] }
        let reports = repeatedReports(for: query)
        guard !repetitions.isEmpty || !reports.isEmpty, canGroupReports(query) else { return [] }
        return repetitions.union(reports)
    }

    func removeRepetitions(from recent: inout [ModelMessage], question: String) {
        let ids = redundant(for: question)
        guard !ids.isEmpty else { return }
        recent.removeAll { $0.sourceMessageID.map(ids.contains) == true }
    }

    func search(_ query: String, automatic: Bool = false) -> [Message] {
        guard !earlier.isEmpty else { return [] }
        let match = HistoryQuery(query)
        let original = TaskContext.historical(query)
        let id = UUID(uuidString: query)
        let dated = query.utf8.count == 10 && query.contains("-")
        var hits = [(index: Int, score: Int, terms: [String])]()
        var documents = [String: Int]()
        // Count a repeated exchange once *before* computing term frequencies
        // and filling the eight available slots. Manual search is unchanged.
        var omitted = automatic ? redundant(for: query) : []
        if automatic {
            // An empty search slot is not a reason to add an earlier copy
            // of the same aside. Keep the latest answer and all user notes.
            omitted.formUnion(lowerPriorityEchoes(for: query).compactMap { localPairs[$0]?.reply })
        }
        for i in earlier.indices {
            let message = earlier[i]
            if omitted.contains(message.id) { continue }
            let exact = id == message.id || (dated && query == message.createdAt.ISO8601Format().prefix(10))
            var terms = [String]()
            let score = exact ? Int.max : match.score(message.text, matches: &terms)
            guard score > 0, exact || !automatic || !match.onlyQualifiers(terms) else { continue }
            if !exact, message.role == .assistant, i > 0, earlier[i - 1].role == .user,
               earlier[i - 1].text.trimmingCharacters(in: .whitespacesAndNewlines) ==
                message.text.trimmingCharacters(in: .whitespacesAndNewlines) { continue }
            for term in terms { documents[term, default: 0] += 1 }
            hits.append((i, score, terms))
        }
        // Count an eligible message once. Ties should favor a distinctive
        // subject over the same output qualifier repeated in progress logs.
        let ranked = hits.map { hit -> (index: Int, score: Int) in
            let frequency = hit.terms.compactMap { documents[$0] }.min() ?? 1
            return (hit.index, hit.score >= 512 ? hit.score : min(511, hit.score * 16 / min(16, frequency)))
        }
        return ranked.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return original ? a.index < b.index : a.index > b.index
        }.prefix(8).map { earlier[$0.index] }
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
        guard prior?.usesPreferredName != true else { return false }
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
        if (trace?.localHistory != nil || trace?.localMemory != nil) && trace?.restricted != true { return false }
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

    mutating func indexCompletedTurn(_ work: Run) {
        let (chatID, id) = (work.chatID, work.inputMessageID)
        guard context.traces[work.id]?.localHistory == nil,
              (context.traces[work.id]?.restricted != true || context.traces[work.id]?.localReplayRevision != nil),
              context.summaries[work.id] == nil,
              runs.contains(where: { $0.id == work.id && $0.status == .completed }),
              let message = app.chats.first(where: { $0.id == chatID })?.messages.first(where: { $0.id == id }),
              work.matches(message), Self.safeNote(message.text), context.forgotten[id] == nil else { return }
        if let request = context.requests[work.id], request.basis != nil {
            guard automaticAllowed(for: request), !Self.isAcknowledgement(message.text),
                  context.traces[work.id]?.sources.contains(where: { $0.kind == .memory }) != true,
                  Self.requestsMemory(message.text)
                    ? (message.text.utf8.count <= 8000 && message.text.count <= 2000)
                    : (request.basis?.refiner != nil && context.traces[work.id]?.restricted == false &&
                       message.text.utf8.count <= 8192)
            else { return }
        }
        context.summaries[work.id] = TurnSummary(chatID: chatID, user: id, reply: work.id,
            excerpt: String(message.text.prefix(320)), revision: app.revision + 1)
    }
}
