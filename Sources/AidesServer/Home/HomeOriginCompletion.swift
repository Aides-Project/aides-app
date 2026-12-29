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
              prior.deviceRole == .origin, !query.replyCheck, !query.recent || prior.recent else { return nil }
        let remaining = request.withoutDeviceQuantifier
            .replacing(/^改(?:查|看|为)/, with: " ")
            .replacing(/\b(?:the\s+)?same\s+(?:results|tasks|jobs)\b|这些|那些/, with: " ")
        guard HomeListIntent.containsOnlyPredicates(remaining) else { return nil }
        var result = prior.removing(.origin)
        if !language.states.isEmpty { result.statuses = language.states }
        result.countOnly = query.countOnly
        return result
    }
}

extension HomeListIntent {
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
    static func suppliedRole(_ text: String) -> HomeOverviewQuery.DeviceRole? {
        // Parse the actual response before a fresh-search parser can
        // consume "the target device" as an unfilled device argument.
        guard text.utf8.count <= 256 else { return nil }
        let field = text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "。.!！?？")))
            .replacing(/^(?:(?:i (?:meant|mean)|change|just) )(?:the )?|^the |^(?:我)?(?:是说|说的是|想换的是|改的是)/, with: "")
            .replacing(/\s+only$/, with: "")
        if let role = Self.roleName(field) { return role }
        // Resolve a role description only in response to a pending role
        // question. Neither a second device nor a new filter is allowed.
        if field.wholeMatch(of: /submitting (?:computer|device)|(?:computer|device) i submitted (?:them|it) from|(?:从哪台)?(?:提交|发起)(?:任务)?(?:的那台)?/) != nil {
            return .origin
        }
        if field.wholeMatch(of: /(?:that['’]s )?where (?:i want (?:it|them) to|they (?:are|were) supposed to) run|(?:交给哪台|负责)(?:执行|跑)(?:任务)?(?:的那台)?/) != nil {
            return .target
        }
        return nil
    }

    static func roleName(_ name: String) -> HomeOverviewQuery.DeviceRole? {
        switch name {
        case "发起", "发起端", "发起设备", "提交端", "来源", "origin", "origin device", "originating device", "source", "submitted from":
            return .origin
        case "目标", "目标设备", "目标端", "target", "target device", "execution target", "assigned device", "destination", "执行的机器":
            return .target
        default: return nil
        }
    }
}

extension HomeOverviewQuery {
    func removing(_ role: DeviceRole) -> Self {
        var copy = self
        if role == .target {
            copy.assignedTarget = nil
            copy.intersectingTarget = nil
        }
        if deviceRole == role {
            copy.deviceRole = copy.assignedTarget == nil ? nil : .target
            copy.participant = nil
        }
        return copy
    }
}

extension HomeTurnIntent {
    /// A second, complete clause can keep a role or replace a status.
    /// Neither is a part of the device name. An ordinary state predicate
    /// without an explicit edit still intersects the previous query.
    static func deviceModifier(_ text: String) -> (rest: String, role: HomeOverviewQuery.DeviceRole?, status: WorkStatus?)? {
        let clauses = text.split { ",，;；。".contains($0) }
        guard clauses.count == 2 else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        for index in clauses.indices {
            let clause = clauses[index].lowercased().trimmingCharacters(in: trim)
            let noun = clause.replacing(/^(?:(?:please )?keep (?:the )?|请?(?:保留|保持))/, with: "")
                .replacing(/(?: unchanged|不变|照原样)$/, with: "")
            let rest = clauses[1 - index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard rest.contains(/(?i)\b(?:origin|target)\b|目标|发起/) else { continue }
            let subject = HomeWorkspaceLanguage.subject(text)
            guard !subject.ambiguous, subject.label == nil else { return nil }
            if noun != clause, let role = HomeListIntent.roleName(noun.replacing(/(?:的?条件| filter)$/, with: "")) {
                return (rest, role, nil)
            }
            if rest.lowercased().prefixMatch(of: HomeListIntent.deviceReplacement) != nil,
               case .status(let states) = HomeListIntent(clause).filterDirective,
               states.count == 1, let status = states.first {
                return (rest, nil, status)
            }
        }
        return nil
    }

    /// Only a complete directive can release a constraint. Parse the
    /// remaining query normally, without treating a filter as a name.
    static func releaseClause(_ text: String) -> (role: HomeOverviewQuery.DeviceRole?, rest: String)? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = raw.replacing(/(?i)^(?:(?:do not|don['’]t|never)\s+|不要|别|无需|不必)/, with: "")
        guard let part = words.prefixMatch(of: /(?i)^(?:(?:(?:now|please|can you)\s+)?(?:(?:drop|remove|ignore|clear)\s+(?:the\s+)?(?:target|origin)(?:\s+(?:device|filter|restriction))?|leave\s+(?:the\s+)?(?:target|origin)\s+open)|(?:先|这次|请)?(?:不再?限[定制]?|取消|解除)(?:目标|发起)(?:设备|端)?(?:限制)?)(?:\s*[,，。.!?？！;；]\s*|$)/) else { return nil }
        if raw != words { return (nil, text) }
        let origin = part.output.lowercased().contains("origin") || part.output.contains("发起")
        return (origin ? .origin : .target, String(words[part.range.upperBound...]))
    }

    /// Apply one role at a time. Cursor restoration uses these same
    /// edits, so later changes to the other role remain independent.
    func editing(_ field: HomeOverviewQuery.DeviceRole, of prior: HomeOverviewQuery,
                 in state: ServerState, caller: UUID) -> HomeOverviewQuery? {
        guard let releasedRole, field != .execution, prior.deviceRole != .execution,
              prior.focus == .progress, !prior.replyCheck, !prior.retryAdvice,
              !request.quoted, !request.subject.ambiguous, !request.originClause.blocked,
              request.unfilledRole == nil, !request.invalidAssignment, !query.conflictingDeviceRoles,
              writing == .none, !query.replyCheck, !request.language.negatesStatus,
              !request.language.unsupportedFilter, !request.language.replyPredicate,
              !request.groupsByOrigin, !query.currentPage, query.positions.isEmpty,
              query.absolutePosition == nil, !query.compare, !query.retryAdvice, query.relation == nil,
              query.terms.isEmpty, !query.recent || prior.recent,
              query.statuses.isEmpty || query.statuses == prior.statuses,
              query.deviceRole != releasedRole, query.deviceRole != .execution,
              query.deviceRole != .origin || query.assignedTarget == nil,
              query.deviceRole != nil || HomeListIntent.containsOnlyPredicates(request.language.text)
        else { return nil }
        if field == releasedRole { return prior.removing(field) }
        guard query.deviceRole == field, let id = query.resolveDevice(in: state, caller: caller),
              let name = state.homeOverviewDeviceName(id) else { return nil }
        return HomeMissingDevice(role: field, base: prior).choosing(.named(HomeOverviewQuery.key(name)), in: state, caller: caller)
    }
}
