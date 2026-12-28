import AidesCore
import AidesExecution
import Foundation

/// Decide what can be sacrificed before dispatch. A reference to earlier
/// context is conservative. It cannot make a workspace source optional.
enum HomeReplyHistory {
    static func freshTopic(_ question: String) -> Bool {
        let line = question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["new topic", "new question", "unrelated question", "change of subject",
                "换个话题", "另一个问题", "新问题", "不接着上面", "换个问题"].contains(where: line.hasPrefix)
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
