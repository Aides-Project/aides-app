import AidesCore
import Foundation

extension HomeTurnIntent {
    /// Only the free-answer and writing paths can turn an interpretation into
    /// prose. Neither has a receipt for what another party did.
    func needsOutcomeEvidence(for page: HomeOverviewPage) -> Bool {
        guard page.completeForModel, page.focus == .general || writing != .none,
              operation != .explanation, !request.subject.ambiguous else { return false }
        let line = request.language.text
        let result = request.verifiesExternalOutcome || request.checksDeliveryEvidence ||
            line.contains(/\b(?:signed for|acknowledge[d]?|accepted|approved|rejected|received)\b|签收|已读|收到/)
        if writing != .none {
            // Checking before composing differs from drafting a question
            // about receipt. A quoted passage is already outside the body.
            return result && (line.contains(/^(?:please |first )?(?:verify|check|confirm)\b|^请?(?:先|帮我)?(?:核实|确认|查明)/) ||
                line.contains(/\bonly (?:if|after|once)\b|只有|(?:确认|核实).{1,32}后再/))
        }
        guard !request.independentScenario, !request.language.replyPredicate,
              line.contains(/\b(?:my|our|recipient|client|customer|they)\b|我的|我们|我发|对方|客户|收件人/),
              line.contains(/^(?:please )?(?:tell me |check |confirm )?(?:who|which|when|did|has|have|was|were|whether)\b|谁|几[点时]|何时|是否|了[没吗]/)
        else { return false }
        if result { return true }
        guard line.contains(/\b(?:message|e?mail|recipient|client|customer)\b|邮件|消息|通知|对方|收件人/) else { return false }
        return line.contains(/\b(?:read|open(?:ed)?|reach(?:ed)?)\b|[看读](?:过|了)/)
    }
}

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
            "draft ", "compose ", "help me write", "帮我写", "拟一", "写一", "起草", "写个", "草拟", "写段", "写一段", "拟个", "拟份", "拟一段", "写成", "写进"
        ]
        // The object of an edit must resolve to the last eligible draft.
        let edit = edits.contains(where: text.contains)
        if edit && text.contains(/\b(?:the|my|our|that|this) (?:\p{L}+ )?draft\b/) { self = .revise }
        else if text.contains(/\bwrite\s/) || requests.contains(where: text.contains) { self = .compose }
        else if edit { self = .revise }
        else { self = .none }
    }
}

extension HomeReplyPlan {
    var supportsGeneration: Bool {
        guard page.completeForModel && !missingPrior else { return false }
        switch writing {
        case .none: return page.allowsFreeAnswer
        case .compose: return true
        case .revise: return draft != nil
        }
    }

    // The host records these indices only when it accepts a generated
    // general answer. Reclassifying the user's prose would lose the
    // original role (e.g. a definition with a quoted word). A source pin
    // always ends the eligible suffix, including on older ledgers.
    var modelHistoryIndices: [Int] { inspection?.positions ?? [] }

    var modelHistory: [(question: String, answer: String)] {
        if let draft { return [(draft.question, draft.answer)] }
        return modelHistoryIndices.map { index in
            let turn = conversation.turns[index]
            return (turn.question, turn.answer)
        }
    }

    var missingPrior: Bool { missingSource != nil }

    private var missingSource: (reason: HomeHistoryEvidence.Source, position: Int?)? {
        guard page.focus == .general, !standaloneExplanation, writing != .revise else { return nil }
        if writing != .none {
            return HomeReplyHistory.requiresPriorEvenIfEmpty(question) && modelHistory.isEmpty ? (.missingContext, nil) : nil
        }
        guard let result = inspection?.result else { return nil }
        return result.required == nil ? (result.missing ?? .missingContext, result.position) : nil
    }

    func answer(interpretation: String?, capacityExceeded: Bool = false) -> (text: String, isDraft: Bool) {
        if missingReceipt {
            return (chinese ? "我无法核实这项结果。请仅贴出对应回执中可公开的部分。" :
                "I can’t verify that outcome. Please paste only the part of the matching receipt that’s safe to share.", false)
        }
        if let missingSource {
            let hint: String
            switch missingSource.reason {
            case .missingPredecessor:
                if let index = missingSource.position, conversation.turns.indices.contains(index) {
                    // Point to the visible reference, never guess which
                    // unavailable statement it referred to or quote it.
                    hint = chinese ? "请补充第 \(index + 1) 轮提到的原句或原值。" :
                        "Please include the original wording or value referred to in turn \(index + 1)."
                } else {
                    hint = chinese ? "请补充这次修改所依据的原句或原值。" :
                        "Please include the original statement or value that the change refers to."
                }
            case .missingIdentifier:
                hint = chinese ? "请核对编号，或贴出包含该编号的记录。" :
                    "Check the identifier or paste the entry containing it."
            case .unknownOwner, .missingSubject:
                hint = chinese ? "请说明要核对的对象和对应的条件。" :
                    "Name the item and the condition you want me to check."
            default:
                hint = chinese ? "请把需要沿用的条件或原句贴到本轮。" :
                    "Please include the relevant condition or wording here."
            }
            return ((chinese ? "我没法核实你指的前文。" : "I can’t verify the earlier context you mean. ") + hint, false)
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
            // A request for delivered results may have no verified page.
            // Do not invite the user to continue through a nonexistent list.
            return (chinese ? "我只能核实主页可见的任务状态，缺少各项结果的正文。请贴入要写进草稿的结果，或改为汇总任务状态。未生成或发送草稿。" :
                "I can check task status in Home, but I don’t have the results to include. Paste those results or ask for a status summary. No draft was created or sent.", false)
        }
        if writing == .none, requested.operation == .replies, page.focus == .detail,
           page.issue == nil, page.rows.count == 1, let task = page.rows.first?.task,
           task.status != .completed, page.replyCount == nil, !page.receiptOnly {
            let status = chinese ? "这项任务尚未确认有助手回复。" : "I can’t confirm an assistant reply for this task. "
            return (status + page.answer(chinese: chinese), false)
        }
        if let prompt = page.devicePrompt {
            return (prompt.message(chinese: chinese, turn: conversation.turns.count), false)
        }
        if page.focus == .choose, page.issue == nil, !page.receiptOnly, !page.unresolvedDevice {
            return (clarification, false)
        }
        guard writing != .none, page.completeForModel else {
            return (page.answer(chinese: chinese, interpretation: writing == .none ? interpretation : nil), false)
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

    /// Describe the missing input without inventing a choice or claiming
    /// that a failed lookup identified a valid list. These examples start a
    /// fresh, authorized search. Pending device replies take their own path.
    private var clarification: String {
        let intent = requested.request
        let query = requested.query
        let language = intent.language
        if requested.update == .clarifyDevice {
            return chinese ? "要改发起端还是目标设备？请同时写明设备名称。" :
                "Which filter should change, origin or target? Include the device name."
        }
        if query.conflictingDeviceRoles {
            return chinese ? "无法同时核实这两个设备条件。请注明任务名、发起设备和目标设备的完整名称。" :
                "I can’t verify both filters. Include the task title and the full names of the originating device and the assigned device."
        }
        if conversation.itemVersion != nil && (intent.quoted || intent.subject.ambiguous) {
            return chinese ? "这段追问关联原事项，无法核实你点名的任务。请回到主页打开相应任务再问。" :
                "This conversation is tied to the original item. Open the named task in Home to ask about it."
        }
        if requested.operation == .receipt || intent.asksForExternalProof {
            return HomeOverviewPage.receiptGuidance().answer(chinese: chinese)
        }
        if query.focus == .change {
            return chinese ? "要更改哪项任务？请用引号标出任务名，再到原任务或审批确认。" :
                "Which task should change? Put its title in quotes and confirm in the original task or approval."
        }
        if language.negatesStatus || language.unsupportedFilter || intent.subject.ambiguous {
            return chinese ? "我无法核实这组筛选条件。请限定一种任务状态，或用引号标出一个任务名。" :
                "I can’t verify those filters. Specify one task status or put one title in quotes."
        }
        if language.awaitedActor == .other {
            return chinese ? "你想查等你处理的任务，还是尚未确认有助手回复的任务？" :
                "Do you mean tasks waiting for you, or tasks with no confirmed assistant reply?"
        }
        if intent.topicClarification != nil {
            return chinese ? "请在同一条问题里说明任务状态和设备是发起端还是目标设备。" :
                "Include the task status and say whether the device was the origin or target in the same question."
        }
        if intent.originClause.blocked {
            return chinese ? "请指定一台要查的发起设备。" : "Specify one originating device to check."
        }
        if intent.quoted {
            return chinese ? "这次无法核实该任务。请修改条件，或到原对话核对。" :
                "I couldn’t verify that task. Try different filters or check the original chat."
        }
        if requested.target == .single, query.positions.isEmpty, query.absolutePosition == nil,
           !language.exceptionsOnly && !language.refersToList {
            return page.answer(chinese: chinese)
        }
        if query.deviceRole != nil || intent.amendsOrigin {
            return chinese ? "要查哪组任务？请补充任务状态或任务名。" :
                "Which tasks should I check? Specify a status or a task title."
        }
        if query.focus == .more || query.requiresList || !query.positions.isEmpty || query.absolutePosition != nil ||
            language.refersToList || language.exceptionsOnly || requested.target == .population {
            return chinese ? "我还不能确定你指哪批任务。可以问“列出全部任务”，或按发起设备和状态限定范围。" :
                "Which tasks should I check? Ask for all tasks, or specify an originating device and status."
        }
        return page.answer(chinese: chinese)
    }
}
