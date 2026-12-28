import AidesCore
import AidesExecution
import Foundation
import Synchronization

#if DEBUG
extension HomeReplyHistory {
    /// Original transcript positions only. No user text or message keys.
    struct Attribution: Codable, Sendable, Hashable {
        typealias Source = HomeHistoryEvidence.Source
        let position: Int?
        let source: Source
        let relatedPosition: Int?
    }

    @TaskLocal static var attribution: (@Sendable (Attribution) -> Void)?
}
#endif

/// Decide what can be sacrificed before dispatch. A reference to earlier
/// context is conservative. It cannot make a workspace source optional.
enum HomeReplyHistory {
    private static let topicHeadings = [
        "new topic", "new question", "unrelated question", "change of subject",
        "switch topics", "on a different topic", "on another subject",
        "换个话题", "另一个问题", "新问题", "不接着上面", "换个问题"
    ]

    /// A user may explicitly set an old subject aside in a separate
    /// clause. Exclude that clause from the next subject, not from the
    /// recorded user question. An instruction to skip one filter inside
    /// a search does not constitute a topic change.
    static func afterTopicBoundary(_ question: String) -> String? {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let split = text.firstIndex(where: { "，,。.;；:：\n".contains($0) }) else { return nil }
        let first = text[..<split].lowercased()
        guard topicHeadings.contains(first) || first.wholeMatch(of: /(?:先)?(?:不用|不看|不接着|不讨论|不提|放下|撇开)(?:刚才|上面|之前|前面|原来|上次)的?(?:任务|清单|话题|问题|内容|对话)|(?:set aside|leave aside|forget) (?:the )?(?:last|previous|earlier) (?:topic|question|tasks?|list)/) != nil else { return nil }
        let next = text[text.index(after: split)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return next.isEmpty ? nil : next
    }

    static func freshTopic(_ question: String) -> Bool {
        let line = question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return topicHeadings.contains(where: line.hasPrefix) ||
            afterTopicBoundary(question) != nil
    }

    static func needsWholeThread(_ question: String) -> Bool {
        let line = question.lowercased()
        return ["first answer", "first question", "first message", "beginning", "original request", "all previous", "everything above", "earliest",
                "最初", "最早", "第一", "开头", "全部", "所有"].contains(where: line.contains)
    }

    /// When a private thread disappears (for example, after withdrawal),
    /// an explicit reference to it cannot become a free-standing prompt.
    static func requiresPriorEvenIfEmpty(_ question: String) -> Bool {
        if freshTopic(question) { return false }
        let text = question.lowercased()
        return ["刚才", "先前那", "上一轮", "上一条", "上次说", "你说过", "你刚说", "之前那", "上面的",
                "previous answer", "previous reply", "earlier answer", "earlier reply", "you said", "you say before",
                "your last response", "last message", "our last conversation"].contains(where: text.contains)
    }

    static func dependsOnEarlierTurns(_ question: String) -> Bool {
        if freshTopic(question) { return false }
        if needsWholeThread(question) { return true }
        let line = question.lowercased()
        if ["之前", "刚才", "前面", "先前", "上面", "上述", "上次", "上一", "上回", "最初", "第一",
            "原来", "前者", "后者", "接着", "继续", "照旧", "沿用", "那个", "它", "这些", "那些",
            "该项", "前几", "更正", "其他条件不变", "呢"].contains(where: line.contains) { return true }
        let words = line.split { !$0.isLetter }
        return !Set(words).isDisjoint(with: ["earlier", "previous", "previously", "above", "before", "first",
            "former", "latter", "those", "these", "them", "it", "that", "same", "again", "instead", "original",
            "continue", "correction", "last", "prior", "then", "revisit", "still", "we"])
    }

    /// nil requires clarification. An empty set permits ordinary recency
    /// trimming. Otherwise preserve the entire group, in transcript order.
    static func required(_ question: String, users: [String], positions: [Int]? = nil, incomplete: Bool = false) -> Set<Int>? {
        assess(question, users: users, positions: positions, incomplete: incomplete).required
    }

    static func assess(_ question: String, users: [String], positions: [Int]? = nil,
                       incomplete: Bool = false) -> (required: Set<Int>?, missing: HomeHistoryEvidence.Source?, position: Int?) {
        if freshTopic(question) { return ([], nil, nil) }
        let order = positions ?? Array(users.indices)
        guard order.count == users.count, order.allSatisfy({ $0 >= 0 }), order == Set(order).sorted() else {
            return (nil, .missingContext, nil)
        }
        var evidence = HomeHistoryEvidence(question, users: users, order: order,
                                           incomplete: incomplete || order != Array(users.indices))
        let required = evidence.required()
        return (required, evidence.missing, evidence.missingPosition)
    }

    /// Leave compact context in place for the real tokenizer's next fit.
    /// Pair size orders optional removals only. It never decides evidence,
    /// clips a message, or overrides the host's required source IDs.
    static func reducing(_ current: ModelContext, requiredPairs: Int) throws -> ModelContext {
        guard current.history.count > requiredPairs * 2 else { throw ModelExecutionError.inputLimit }
        guard requiredPairs > 0 else { return try droppingOldest(current) }
        var minimum = current
        while minimum.history.count > requiredPairs * 2 {
            minimum = try droppingOldest(minimum)
        }
        let pinned = Set(minimum.history.compactMap(\.sourceMessageID))
        guard pinned.count == requiredPairs else { throw ModelExecutionError.inputLimit }
        var remove = Set<UUID>()
        var ordinary: UUID?
        var fallback: UUID?
        for index in stride(from: 0, to: current.history.count, by: 2) {
            let user = current.history[index], reply = current.history[index + 1]
            guard let id = user.sourceMessageID, !pinned.contains(id) else { continue }
            let turn = HomeHistoryTurn(user.text)
            if turn.material {
                // A short user decision can have a very long model reply.
                // Give the complete pair a real fit before sacrificing it.
                fallback = id
            } else {
                if ordinary == nil { ordinary = id }
                if user.text.utf8.count + reply.text.utf8.count > 2_048 { remove.insert(id) }
            }
        }
        if remove.isEmpty, let next = ordinary ?? fallback { remove.insert(next) }
        // An optional orphan can otherwise look like a correction to a
        // different, newly adjacent record in the sparse prompt.
        for index in stride(from: 2, to: current.history.count, by: 2) {
            guard let prior = current.history[index - 2].sourceMessageID, remove.contains(prior),
                  let id = current.history[index].sourceMessageID, !pinned.contains(id) else { continue }
            let turn = HomeHistoryTurn(current.history[index].text)
            if turn.relative || turn.continues { remove.insert(id) }
        }
        guard !remove.isEmpty else { throw ModelExecutionError.inputLimit }
        var reduced = current.prioritizing(citations: [], messages: pinned, lowerPriority: remove)
        for _ in remove { reduced = try droppingOldest(reduced) }
        return reduced
    }

    /// Home supplies complete user and assistant pairs. Guard both shape and
    /// source equality so no other optional-content policy can drop a record.
    static func droppingOldest(_ current: ModelContext) throws -> ModelContext {
        guard current.history.count >= 2, current.history[0].role == .user,
              current.history[1].role == .assistant,
              let reduced = current.discardingOldestOptionalContent(),
              reduced.history.count == current.history.count - 2,
              reduced.blocks.map(\.citation) == current.blocks.map(\.citation) else {
            throw ModelExecutionError.inputLimit
        }
        return reduced
    }
}


extension HomeReplyHistory {
    /// Owned by one immutable reply plan. Constructing a new plan for
    /// authorization checks does not search its history. An unrelated
    /// request can never consult this result.
    final class Inspection: Sendable {
        typealias Result = (required: Set<Int>?, missing: HomeHistoryEvidence.Source?, position: Int?)
        let positions: [Int]
        let question: String
        let users: [String]
        private let incomplete: Bool
        private let decision = Mutex<Result?>(nil)

        init(question: String, conversation: HomeAgentConversation, indices: [Int]) {
            self.question = question
            // A pin interrupts general history even on an old ledger.
            let cut = indices.lastIndex { index in
                let turn = conversation.turns[index]
                return turn.tasks != nil || turn.itemVersions != nil
            }
            positions = cut.map { Array(indices.dropFirst($0 + 1)) } ?? indices
            users = positions.map { conversation.turns[$0].question }
            incomplete = positions.count < conversation.turns.count
        }

        var result: Result {
            decision.withLock { saved in
                if let saved { return saved }
                let value = HomeReplyHistory.assess(question, users: users, positions: positions, incomplete: incomplete)
                saved = value
                return value
            }
        }
    }
}
