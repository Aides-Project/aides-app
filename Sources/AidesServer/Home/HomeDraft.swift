import AidesCore
import Foundation

/// Drafts belong to a single device conversation. The latest draft can
/// supply wording for an edit, but never evidence for a status question.
enum HomeWriting: Sendable {
    case none, compose, revise

    init(question: String) {
        let text = question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // Reporting who should write back is a status question. Keep
        // explicit imperative drafting requests intact.
        if text.contains("write"), HomeWorkspaceLanguage(text).awaitedActor != nil,
           text.contains(/\b(?:to|will|can|could|should) write back\b/),
           !text.hasPrefix("write ") {
            self = .none
            return
        }
        // “The draft” is an object, not an instruction to compose.
        if text.contains(/^(?:did|was|is|has|have|were)\b.*\b(?:the|a|my|our|that|this) draft\b/) {
            self = .none
            return
        }
        let edits = [
            "shorter", "shorten it", "more concise", "make it clearer", "more formal", "less formal",
            "more polite", "rephrase it", "rewrite it", "translate it", "make it warmer", "make that",
            "再短", "更短", "精简", "简短一点", "改短", "再长", "再改", "委婉", "更礼貌", "正式一点",
            "更正式", "口语一点", "换个说法", "换种说法", "改成英文", "改成中文", "语气柔和", "把它改成"
        ]
        let requests = [
            "draft ", "write ", "compose ", "help me write", "帮我写", "拟一", "写一", "起草", "写个", "草拟", "写段", "写一段", "拟个", "拟份", "拟一段", "写成", "写进"
        ]
        if requests.contains(where: text.contains) { self = .compose }
        else if edits.contains(where: text.contains) { self = .revise }
        else { self = .none }
    }
}

extension HomeReplyPlan {
    var supportsGeneration: Bool {
        guard page.completeForModel && !missingPrior else { return false }
        switch writing {
        case .none: return page.canAskModel(for: promptBody)
        case .compose: return true
        case .revise: return draft != nil
        }
    }

    var modelHistoryIndices: [Int] {
        guard page.focus == .general, !standaloneExplanation, writing == .none, !HomeReplyHistory.freshTopic(question) else { return [] }
        var history: [Int] = []
        for index in generalIndices.reversed() {
            let turn = conversation.turns[index]
            guard turn.tasks == nil, turn.itemVersions == nil,
                  HomeWriting(question: HomeListIntent(turn.question).subject.body) == .none,
                  HomeOverviewQuery(turn.question).focus == .general else { break }
            history.insert(index, at: 0)
        }
        return history
    }

    var modelHistory: [(question: String, answer: String)] {
        if let draft { return [(draft.question, draft.answer)] }
        return modelHistoryIndices.map { index in
            let turn = conversation.turns[index]
            return (turn.question, turn.answer)
        }
    }

    var missingPrior: Bool {
        guard page.focus == .general, !standaloneExplanation, writing != .revise else { return false }
        if writing != .none { return HomeReplyHistory.requiresPriorEvenIfEmpty(question) && modelHistory.isEmpty }
        let indices = modelHistoryIndices
        let users = indices.map { conversation.turns[$0].question }
        return HomeReplyHistory.required(question, users: users, positions: indices,
                                         incomplete: users.count < conversation.turns.count) == nil
    }

    func answer(interpretation: String?, capacityExceeded: Bool = false) -> (text: String, isDraft: Bool) {
        if missingPrior {
            return (chinese ? "我没法核实你指的前文。请把需要沿用的条件或原句贴到本轮。" :
                "I can’t verify the earlier context you mean. Please include the relevant condition or wording here.", false)
        }
        if capacityExceeded {
            if page.focus == .general, !modelHistory.isEmpty, writing == .none {
                return (chinese ? "本地模型无法完整容纳所需前文。请把相关原话和后续更正一起贴到本轮。" :
                    "The local model can’t fit the required context. Please include the original wording and any corrections here.", false)
            }
            let facts = page.rows.isEmpty ? "" : page.answer(chinese: chinese) + "\n\n"
            let reason = chinese ? "本地模型无法完整容纳所需资料。请缩小范围或选定一项后重试。" :
                "The local model can’t fit all required facts. Please narrow the request or select one item."
            return (facts + reason, false)
        }
        if writing == .compose, page.issue == .narrow {
            let note = chinese ? "未生成或发送草稿。请补充要写入的结果。" :
                "No draft was created or sent. Please supply the results to include."
            return (page.answer(chinese: chinese) + " " + note, false)
        }
        guard writing != .none, page.completeForModel else {
            return (page.answer(chinese: chinese, interpretation: interpretation), false)
        }
        if writing == .revise && draft == nil {
            return (chinese ? "没有可安全沿用的上一版草稿。请贴入想修改的文字。" :
                    "There’s no current draft to edit here. Paste the text you want to revise.", false)
        }
        guard let text = interpretation?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return (chinese ? "本地模型当前不可用，未生成或发送草稿。" :
                    "The local model is unavailable. No draft was created or sent.", false)
        }
        return ((chinese ? "草稿（未发送）\n" : "Draft (not sent)\n") + text, true)
    }
}
