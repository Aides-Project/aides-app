import AidesCore
import Foundation

/// A caller with lookup consent can replace low-value tail pairs with
/// earlier exchanges. Only the same conversation and recipient qualify.
/// Never populate the planner's searchable history or the local task graph.
struct SubscriptionRecall {
    let slots: Set<Int>
    let originals: Set<UUID>

    init?(request: ContextRequest, state: ServerState, chat: Chat, index: Int,
          turns: [[Message]], order: [UUID: Int], count: Int, runs: [UUID: Run]) {
        guard count == 6, turns.count > count, request.basisVersion == 1,
              let basis = request.basis, basis.target.provider == .chatGPT,
              basis.approvedCloud, !basis.blocksDiscovery, basis.recall?.excludesHistory == false,
              basis.attachmentDigest == nil, let grants = basis.workspaceRead,
              request.sensitiveReply == nil, request.projectWork == nil, request.handoffDigest == nil,
              request.editIntent == nil, request.queuedAfter == nil, request.steering.sequence == 0,
              !request.steering.noLookup, request.deviceTurn?.action == nil, request.deviceTurn?.target == nil,
              request.deviceTurn?.clarify != true, var choice = request.selection, choice.lookup,
              choice.modelID == request.modelID, choice.connectionID == request.connectionID,
              choice.credentialRevision == request.credentialRevision,
              request.scope.workspaceID == state.workspaceID, chat.id == request.scope.chatID, chat.archivedAt == nil,
              (try? state.resolve(chat))?.path == request.scope.path,
              chat.messages.indices.contains(index), chat.messages[index].id == request.origin,
              chat.messages[index].role == .user, (try? state.requirePairedDevice(request.deviceID)) != nil
        else { return nil }
        choice.lookup = false
        guard choice.compatibleWithMessageOnly, choice.messageOnly != true,
              let frozen = grants.frozen(for: MemoryWorkspaceAdapter()),
              frozen["chat/\(chat.id)"] != nil else { return nil }
        let question = chat.messages[index].text
        guard question.utf8.count <= 1024, CloudBoundary.classify(question) == .ordinary,
              !TurnOmission.hasNegativeScope(question),
              let matches = Self.match(question, turns: turns, order: order, end: index),
              matches.count <= count - 2, let first = matches.min(), first < turns.count - count
        else { return nil }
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
            else { return nil }
        }
        slots = keep
        originals = Set(matches.flatMap { turns[$0].map(\.id) })
    }

    // First find the longest consecutive run of subject terms, then
    // require corroboration. Never fall back from a single precise hit to
    // a shorter shared suffix. Equally strong, inconsistent chains abstain.
    private static func namedSlots(_ candidates: [Int: String], question: String,
                                   subject: HistoryQuery) -> Set<Int>? {
        guard (2...8).contains(candidates.count) else { return nil }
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
        guard let winner, winner.count >= 2 else { return nil }
        return winner
    }

    /// Use only words supplied directly by the user. An assistant repeating a
    /// code, another identifier sharing its prefix, or a quotation cannot seed a chain.
    static func match(_ question: String, turns: [[Message]], order: [UUID: Int], end: Int) -> Set<Int>? {
        let direct = RecallPolicy.direct(question)
        guard TaskContext.asksCurrent(direct) || TaskContext.recalls(direct) ||
              TaskContext.historical(direct) || TaskContext.continues(direct) ||
              direct.contains(/[?？]/) else { return nil }
        let query = TaskContext.recentSubject(direct)
        let identifiers = query.identifiers
        guard identifiers.count <= 1 else { return nil }
        let tokens = Set(query.searchTerms)
        guard !identifiers.isEmpty || query.strongTopic(in: tokens) else { return nil }

        var expected = end
        var remaining = 256 * 1024
        var candidates = [Int: String]()
        for i in turns.indices.reversed().prefix(256) {
            let user = turns[i][0], answer = turns[i][1]
            guard order[user.id] == expected - 2, order[answer.id] == expected - 1 else { break }
            expected -= 2
            remaining -= user.text.utf8.count
            guard remaining >= 0, user.text.utf8.count <= 4096 else { break }
            var terms = [String]()
            _ = query.score(user.text, matches: &terms)
            let hits = Set(terms).intersection(tokens)
            if identifiers.isEmpty ? query.strongTopic(in: hits) : identifiers.isSubset(of: hits) {
                let text = RecallPolicy.direct(user.text)
                var verified = [String]()
                _ = query.score(text, matches: &verified)
                if hits.isSubset(of: verified) {
                    let ids = HistoryQuery(text).identifiers
                    guard ids == identifiers else { return nil }
                    candidates[i] = text
                    if candidates.count > 8 { return nil }
                }
            }
            if TaskContext.startsScope(user.text) { break }
        }
        guard !candidates.isEmpty else { return nil }
        let anchors: Set<Int>
        if identifiers.isEmpty {
            guard let named = Self.namedSlots(candidates, question: direct, subject: query) else { return nil }
            anchors = named
        } else {
            anchors = Set(candidates.keys)
        }
        guard anchors.count <= 4 else { return nil }
        var matches = anchors
        for i in anchors {
            var j = i + 1
            while j < turns.count, !anchors.contains(j) {
                let text = turns[j][0].text
                guard text.utf8.count <= 240, RecallPolicy.direct(text) == text,
                      DecisionResponse(text) != nil || TaskContext.amendment(text) else { break }
                guard HistoryQuery(text).identifiers.isEmpty else { return nil }
                matches.insert(j)
                if matches.count > 4 { return nil }
                j += 1
            }
        }
        return matches
    }
}
