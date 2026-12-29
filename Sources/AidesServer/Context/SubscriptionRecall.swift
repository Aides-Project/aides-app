import AidesCore
import Foundation

/// A caller with lookup consent can replace low-value tail pairs with
/// earlier exchanges. Only the same conversation and recipient qualify.
/// Never populate the planner's searchable history or the local task graph.
struct SubscriptionRecall {
    // A test can observe a single host preparation without accessing text,
    // identifiers or the recipient. The release build has no observer.
    enum Stage: String, Sendable {
        case withinTail, consentOff, requestScope, selectionConflict, noGrant
        case questionSize, sensitive, negativeScope, notFollowUp, multipleIDs, weakSubject
        case named, numbered, inspected, discontinuity, textBudget, pairBudget, topicBoundary
        case ambiguousIDs, quotedHit, directHit, tooManyHits, noHit, singleNameHit
        case sharedName, tiedNames, uniqueExactHit, anchors, linked, adjacentID
        case groupBudget, tailOnly, unreplayable, selected, interveningRule
    }
    #if DEBUG
    @TaskLocal static var observe: (@Sendable (Stage, Int?) -> Void)?
    #endif

    @inline(__always)
    private static func emit(_ stage: Stage, _ position: Int? = nil) {
        #if DEBUG
        observe?(stage, position)
        #endif
    }

    let slots: Set<Int>
    let originals: Set<UUID>

    init?(request: ContextRequest, state: ServerState, chat: Chat, index: Int,
          turns: [[Message]], order: [UUID: Int], count: Int, runs: [UUID: Run]) {
        guard count == 6, turns.count > count else { Self.emit(.withinTail); return nil }
        guard request.selection?.lookup == true else { Self.emit(.consentOff); return nil }
        guard request.basisVersion == 1,
              let basis = request.basis, basis.target.provider == .chatGPT,
              basis.approvedCloud, !basis.blocksDiscovery, basis.recall?.excludesHistory == false,
              basis.attachmentDigest == nil, let grants = basis.workspaceRead,
              request.sensitiveReply == nil, request.projectWork == nil, request.handoffDigest == nil,
              request.editIntent == nil, request.queuedAfter == nil, request.steering.sequence == 0,
              !request.steering.noLookup, request.deviceTurn?.action == nil, request.deviceTurn?.target == nil,
              request.deviceTurn?.clarify != true, var choice = request.selection,
              choice.modelID == request.modelID, choice.connectionID == request.connectionID,
              choice.credentialRevision == request.credentialRevision,
              request.scope.workspaceID == state.workspaceID, chat.id == request.scope.chatID, chat.archivedAt == nil,
              (try? state.resolve(chat))?.path == request.scope.path,
              chat.messages.indices.contains(index), chat.messages[index].id == request.origin,
              chat.messages[index].role == .user, (try? state.requirePairedDevice(request.deviceID)) != nil
        else { Self.emit(.requestScope); return nil }
        choice.lookup = false
        guard choice.compatibleWithMessageOnly, choice.messageOnly != true else {
            Self.emit(.selectionConflict)
            return nil
        }
        guard let frozen = grants.frozen(for: MemoryWorkspaceAdapter()),
              frozen["chat/\(chat.id)"] != nil else { Self.emit(.noGrant); return nil }
        let question = chat.messages[index].text
        guard question.utf8.count <= 1024 else { Self.emit(.questionSize); return nil }
        guard CloudBoundary.classify(question) == .ordinary else { Self.emit(.sensitive); return nil }
        guard !TurnOmission.hasNegativeScope(question) else { Self.emit(.negativeScope); return nil }
        guard let matches = Self.match(question, turns: turns, order: order, end: index) else { return nil }
        guard matches.count <= count - 2 else { Self.emit(.groupBudget); return nil }
        guard let first = matches.min(), first < turns.count - count else { Self.emit(.tailOnly); return nil }
        // Do not silently bridge a gap, transfer an old answer to a different
        // topic, or fit only the proposal without the acceptance/withdrawal.
        var keep = matches
        for slot in turns.indices.reversed() where keep.count < count { keep.insert(slot) }
        let old = keep.filter { $0 < turns.count - count }
        let adapter = MemoryWorkspaceAdapter()
        for slot in old {
            let user = turns[slot][0]
            guard let pos = order[user.id], let run = runs[user.id],
                  adapter.permitsRecall(run, in: chat, at: pos, state: state, request: request, frozen: frozen)
            else { Self.emit(.unreplayable, order[user.id]); return nil }
        }
        Self.emit(.selected)
        slots = keep
        originals = Set(matches.flatMap { turns[$0].map(\.id) })
    }

    // First find the longest consecutive run of subject terms, then
    // require corroboration. Never fall back from a single precise hit to
    // a shorter shared suffix. Equally strong, inconsistent chains abstain.
    private static func namedSlots(_ candidates: [Int: String], question: String,
                                   subject: HistoryQuery) -> Set<Int>? {
        guard (2...8).contains(candidates.count) else { emit(.singleNameHit); return nil }
        let keys = Set(subject.searchTerms)
        let words = HistoryQuery.orderedWords(question)
        let sources = candidates.mapValues(HistoryQuery.orderedWords)
        var best = 0
        var winner: Set<Int>?
        for start in words.indices.dropLast() where keys.contains(words[start]) {
            for length in 2...min(12, words.count - start) {
                guard keys.contains(words[start + length - 1]) else { break }
                let span = words[start..<(start+length)]
                guard length >= best, subject.strongTopic(in: span) else { continue }
                let slots = Set(sources.compactMap { slot, tokens in
                    tokens.indices.contains(where: { tokens[$0...].starts(with: span) }) ? slot : nil
                })
                if slots.isEmpty { break }
                if length > best { winner = slots; best = length }
                else if winner != slots { winner = nil }
            }
        }
        guard let winner else { emit(best == 0 ? .sharedName : .tiedNames); return nil }
        guard winner.count >= 2 else { emit(.uniqueExactHit); return nil }
        return winner
    }

    /// Only the user can connect the middle rule to both verified turns.
    /// Do not infer a relationship from proximity, assistant prose or an
    /// object mentioned only in a quote. Return the complete pair unchanged.
    private static func linksRule(_ index: Int, in turns: [[Message]], subject: HistoryQuery) -> Bool {
        let first = turns[index - 1], next = turns[index + 1], middle = turns[index]
        let text = middle[0].text
        guard TaskContext.adjacentResponse(first[1], reply: middle[0]),
              TaskContext.adjacentResponse(middle[1], reply: next[0]),
              !TaskContext.startsScope(text), RecallPolicy.direct(text) == text,
              !TurnOmission.hasNegativeScope(text), !text.contains(/\n|[;；]/),
              !HistoryQuery(text).hasIdentifier else { return false }
        // Compare content words and overlapping ideograph pairs, excluding
        // labels, punctuation, numbers and stop words. An unrelated object
        // at the start of the condition cannot be silently dropped.
        func content(_ text: String) -> Set<String> {
            Set(HistoryQuery(text).searchTerms.filter { word in
                (word.count >= 4 || word.first?.unicodeScalars.first?.properties.isIdeographic == true) &&
                    !word.contains(where: \.isNumber)
            })
        }
        let words = content(text)
        let left = content(RecallPolicy.direct(first[0].text))
        let right = content(RecallPolicy.direct(next[0].text))
        guard let leading = HistoryQuery.orderedWords(text).first(where: words.contains),
              left.contains(leading) || right.contains(leading),
              !words.isDisjoint(with: subject.searchTerms) else { return false }
        let a = words.intersection(left), b = words.intersection(right)
        return !a.isEmpty && !b.isEmpty && a.union(b).count >= 3 &&
            !a.symmetricDifference(b).isEmpty
    }

    /// Use only words supplied directly by the user. An assistant repeating a
    /// code, another identifier sharing its prefix, or a quotation cannot seed a chain.
    static func match(_ question: String, turns: [[Message]], order: [UUID: Int], end: Int) -> Set<Int>? {
        let direct = RecallPolicy.direct(question)
        guard TaskContext.asksCurrent(direct) || TaskContext.recalls(direct) ||
              TaskContext.historical(direct) || TaskContext.continues(direct) ||
              direct.contains(/[?？]/) else { emit(.notFollowUp); return nil }
        let query = TaskContext.recentSubject(direct)
        let identifiers = query.identifiers
        guard identifiers.count <= 1 else { emit(.multipleIDs); return nil }
        let tokens = Set(query.searchTerms)
        guard !identifiers.isEmpty || query.strongTopic(in: tokens) else { emit(.weakSubject); return nil }
        emit(identifiers.isEmpty ? .named : .numbered)

        var expected = end
        var remaining = 256 * 1024
        var candidates = [Int: String]()
        for i in turns.indices.reversed() {
            guard turns.count - i <= 256 else { emit(.pairBudget); break }
            let user = turns[i][0], answer = turns[i][1]
            guard order[user.id] == expected - 2, order[answer.id] == expected - 1 else {
                emit(.discontinuity, expected - 2)
                break
            }
            expected -= 2
            remaining -= user.text.utf8.count
            guard remaining >= 0, user.text.utf8.count <= 4096 else { emit(.textBudget, expected); break }
            emit(.inspected, expected)
            var terms = [String]()
            _ = query.score(user.text, matches: &terms)
            let hits = Set(terms).intersection(tokens)
            if identifiers.isEmpty ? query.strongTopic(in: hits) : identifiers.isSubset(of: hits) {
                let text = RecallPolicy.direct(user.text)
                var verified = [String]()
                _ = query.score(text, matches: &verified)
                if hits.isSubset(of: verified) {
                    let ids = HistoryQuery(text).identifiers
                    guard ids == identifiers else { emit(.ambiguousIDs, expected); return nil }
                    emit(.directHit, expected)
                    candidates[i] = text
                    if candidates.count > 8 { emit(.tooManyHits); return nil }
                } else { emit(.quotedHit, expected) }
            }
            if TaskContext.startsScope(user.text) { emit(.topicBoundary, expected); break }
        }
        guard !candidates.isEmpty else { emit(.noHit); return nil }
        let anchors: Set<Int>
        if identifiers.isEmpty {
            guard let named = Self.namedSlots(candidates, question: direct, subject: query) else { return nil }
            anchors = named
        } else {
            anchors = Set(candidates.keys)
        }
        #if DEBUG
        for i in anchors { emit(.anchors, order[turns[i][0].id]) }
        #endif
        guard anchors.count <= 4 else { emit(.groupBudget); return nil }
        var matches = anchors
        for i in anchors {
            var j = i + 1
            while j < turns.count, !anchors.contains(j) {
                let text = turns[j][0].text
                guard text.utf8.count <= 240, RecallPolicy.direct(text) == text,
                      DecisionResponse(text) != nil || TaskContext.amendment(text) else { break }
                guard HistoryQuery(text).identifiers.isEmpty else { emit(.adjacentID, order[turns[j][0].id]); return nil }
                emit(.linked, order[turns[j][0].id])
                matches.insert(j)
                if matches.count > 4 { emit(.groupBudget); return nil }
                j += 1
            }
        }
        // A single intervening rule may complete an already bounded group.
        // Its grant is verified like every other older pair before selection.
        for i in anchors where anchors.contains(i + 2) && !matches.contains(i + 1) {
            guard Self.linksRule(i + 1, in: turns, subject: query) else { continue }
            guard matches.count < 4 else { emit(.groupBudget); return nil }
            matches.insert(i + 1)
            emit(.interveningRule, order[turns[i + 1][0].id])
        }
        return matches
    }
}
