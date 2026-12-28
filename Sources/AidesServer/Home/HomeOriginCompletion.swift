import AidesCore
import Foundation

extension HomeTurnIntent {
    /// Removing an origin changes a verified search. It is never a
    /// missing name and never permission to discard an unknown filter.
    func removingOrigin(from prior: HomeOverviewQuery) -> HomeOverviewQuery? {
        let language = request.language
        guard update == .removeOrigin, !language.unsupportedFilter, !language.negatesStatus,
              language.states.count <= 1, !request.groupsByOrigin, !request.quoted,
              !request.originClause.blocked, request.originClause.name == nil,
              prior.assignedTarget == nil, !query.replyCheck, !query.recent || prior.recent else { return nil }
        let remaining = request.withoutDeviceQuantifier
            .replacing(/\b(?:the\s+)?same\s+(?:results|tasks|jobs)\b|这些|那些/, with: " ")
        guard HomeListIntent.containsOnlyPredicates(remaining) else { return nil }
        var result = prior
        result.deviceRole = nil
        result.participant = nil
        if !language.states.isEmpty { result.statuses = language.states }
        result.countOnly = query.countOnly
        return result
    }

    /// Preview and apply the same edit to the same private question. A
    /// turn index is sufficient to replay it on restart. Never store a
    /// proposed alias as a grant or reuse the earlier list of results.
    func replacingOrigin(with device: HomeOverviewQuery.Participant) -> HomeOverviewQuery? {
        guard operation != .receipt, writing == .none, query.assignedTarget == nil,
              query.focus == .progress, query.deviceRole == .origin,
              case .named = query.participant, !request.earlierPopulation,
              !request.groupsByOrigin, !request.language.refersToList,
              !request.language.unsupportedFilter, !request.language.negatesStatus,
              !request.asksForExternalProof, !request.originClause.blocked,
              !request.subject.ambiguous, query.positions.isEmpty,
              query.absolutePosition == nil, !query.currentPage else { return nil }
        let body = request.language.text
        guard !body.contains(/\b(?:projects?|areas?|yesterday|today|tomorrow|since|between|except|excluding|(?:last|this|next)\s+(?:day|week|month|year))\b|项目|领域|昨天|今天|明天|以来|[上下本这](?:一?周|个?月|星期)/),
              request.hasBoundedOrigin else { return nil }
        var selection = query
        selection.participant = device
        return selection
    }
}

extension HomeListIntent {
    /// Only a governed device noun or an explicit empty device slot can
    /// be filled. An unaccounted word elsewhere may be a title or another
    /// filter. Never offer to complete that question with a name alone.
    fileprivate var hasBoundedOrigin: Bool {
        var text = language.text
        let prefix = /\b(?:from|(?:submitted|started|created|initiated|sent|launched)\s+(?:by|on|via))\s+/
        if let start = text.firstMatch(of: prefix) {
            let suffix = text[start.range.upperBound...]
            let stop = suffix.firstMatch(of: /\s+(?:and|or|except|in|on|at|for|of|from|is|are|has|have|had|did|do|does|which|who|that|were|was|still|remain|failed|queued|running|completed)\b|[,;.!?]/)
            let end = stop?.range.lowerBound ?? text.endIndex
            guard !text[start.range.upperBound..<end].isEmpty else { return false }
            text.replaceSubrange(start.range.lowerBound..<end, with: " ")
        } else if let source = text.firstMatch(of: /(?:由|从|来自|发起(?:端|设备)(?:为|是))\s*[^、，,。；;!?！？]{1,64}?\s*(?:上?(?:发起|提交|创建|发出)的?|的|$)/) {
            text.replaceSubrange(source.range, with: " ")
        } else if let source = text.firstMatch(of: /发起(?:设备|端)的/) {
            text.replaceSubrange(source.range, with: " ")
        } else {
            return sourceArgument != nil && !language.workspace
        }
        return Self.containsOnlyPredicates(text)
    }

    /// Changing the predicate for one fixed origin is a new scan. A
    /// question about "those tasks" remains a subset and must intersect.
    var sameOriginStatus: WorkStatus? {
        guard !quoted, !language.negatesStatus, !language.unsupportedFilter,
              !language.replyPredicate, !language.refersToList, !language.exceptionsOnly,
              !language.text.contains(/其中|之中|里面|\b(?:among|within|of those|of them)\b/),
              !language.text.contains(/目标|主机|执行设备|\b(?:target|host|assigned|executed)\b/),
              language.states.count == 1 else { return nil }
        let cue = /(?:\b(?:the\s+|that\s+)?same\s+(?:originating\s+)?(?:device|computer|origin|source)\b|(?:发起端|设备|来源)(?:保持)?不变|同一(?:个|台)?(?:发起端|设备|电脑|来源)(?:发起的)?)/
        guard let part = language.text.firstMatch(of: cue) else { return nil }
        let rest = language.text.replacingCharacters(in: part.range, with: " ")
            .replacing(/\b(?:keep|but|instead)\b|还是|改(?:查|看|为)/, with: " ")
        return Self.containsOnlyPredicates(rest) ? language.states.first : nil
    }

    static func containsOnlyPredicates(_ raw: String) -> Bool {
        var text = raw
        if text.contains(where: { !$0.isASCII }) {
            for token in HomeOverviewQuery.chineseGrammar {
                text = text.replacingOccurrences(of: token, with: " ")
            }
        }
        let grammar = HomeOverviewQuery.grammar.union(HomeWorkspaceLanguage.scopeTokens)
        return text.split { !$0.isLetter && !$0.isNumber }.allSatisfy { grammar.contains(String($0)) }
    }
}

extension HomeListIntent {
    /// A short role answer carries neither a new name nor a new status.
    var suppliedRole: HomeOverviewQuery.DeviceRole? {
        guard !quoted, !subject.ambiguous else { return nil }
        switch language.text {
        case "发起", "发起端", "发起设备", "提交端", "来源", "origin", "originating device", "source", "submitted from":
            return .origin
        case "目标", "目标设备", "目标端", "target", "target device", "assigned device":
            return .target
        default: return nil
        }
    }
}
