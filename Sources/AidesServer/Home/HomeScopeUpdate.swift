import AidesCore
import Foundation

/// What part of the previous search, if any, the user is changing.
/// Only a subset or a page can reuse the previous membership proof.
/// Changing the source starts a fresh authorized scan of that search.
enum HomeScopeUpdate {
    case subset, replaceOrigin, removeOrigin, independent

    init(_ intent: HomeListIntent, query: HomeOverviewQuery) {
        if intent.quoted || intent.wholeWorkspace {
            self = .independent
        } else if intent.combinesDevices {
            self = .removeOrigin
        } else if intent.language.refersToList || intent.earlierPopulation ||
                    intent.language.text.contains(/其中|之中|里面|\b(?:within|among|of those|of them)\b/) {
            self = .subset
        } else if intent.sourceArgument != nil || intent.originCorrection != nil || intent.localDevice ||
                    query.deviceRole == .origin && intent.language.text.contains(/换|改为|改成|\binstead\b/) {
            self = .replaceOrigin
        } else {
            self = .subset
        }
    }
}

extension HomeListIntent {
    /// Parse the governed noun, never an arbitrary substring of the user's
    /// question. "on" without an origin verb is not an originating device.
    var sourceArgument: String? {
        let text = language.text
        guard !language.unsupportedFilter, !groupsByOrigin, !language.allDevices, !language.negatesStatus,
              !text.contains(/\b(?:project|area|since|between|before|after|yesterday|tomorrow)\b|项目|领域|昨天|明天|以来/) else { return nil }
        if let match = text.firstMatch(of: /\b(?:i\s+)?(?:started|start|submitted|launched|created|initiated)\s+(?:on|from)\s+(?:my\s+)?([^,;.!?]+)$/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let match = text.firstMatch(of: /(?:^|[，,、\s]|换成|改为|改成|那|从|由|来自)([^，,。、\s]+?)\s*上?\s*(?:发起|提交|创建)(?:的|[，,、]|$)/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        return nil
    }

    var combinesDevices: Bool {
        let text = language.text
        return (language.allDevices && !groupsByOrigin) ||
            text.contains(/\b(?:across|counting|including|on|from)\s+(?:both|all)\s+(?:macs|computers|devices)\b/) ||
            text.contains(/(?:两|二|所有|全部|各)(?:个|台)?(?:设备|电脑)(?:一起|合并|合计|都)|(?:不用|不再|不要|不)(?:按|区)?分设备/)
    }

    /// Only strip a source quantifier. Every other qualifier must
    /// still be parsed as part of the task predicate or left unresolved.
    var withoutDeviceQuantifier: String {
        language.text
            .replacing(/\b(?:(?:across|counting|including|on|from)\s+)?(?:both|all|every)\s+(?:macs?|computers?|devices?)\b/, with: " ")
            .replacing(/(?:两|二|所有|全部|各)(?:个|台)?(?:设备|电脑)(?:一起算|一起|合并|合计|都)?|(?:不用|不再|不要|不)(?:按|区)?分设备了?/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    /// A bounded, self-contained workspace overview can be preceded by
    /// conversational context. Never treat a free-standing "from" in
    /// that background as a task source.
    var workspaceOverview: Bool {
        guard !quoted, language.workspace, language.states.isEmpty,
              !language.unsupportedFilter, !language.replyPredicate, !originVerb else { return false }
        let parts = language.text.split(whereSeparator: { "。.!！,，".contains($0) })
        guard let last = parts.last, parts.count <= 2 else { return false }
        if parts.count > 1 {
            let first = HomeWorkspaceLanguage(String(parts[0]))
            guard !first.workspace, first.states.isEmpty,
                  first.text.contains(/^(?:i(?:['’]ve|['’]m| have| am| was)\b|我?(?:刚|忙|才))/),
                  !first.text.contains(/项目|领域|工作|设备|时间|昨天|今天|\b(?:device|project|area|today|yesterday|since|only)\b/) else { return false }
        }
        var body = last.trimmingCharacters(in: .whitespaces)
        let clause = HomeWorkspaceLanguage(body)
        guard clause.words.contains("workspace") || body.contains("工作区"),
              !clause.words.isDisjoint(with: ["jobs", "tasks"]) || body.contains("任务"),
              !clause.words.isDisjoint(with: ["doing", "progress", "progressing", "coming"]) ||
                body.contains(/进度|进展|情况/) else { return false }
        // Once the subject and question type are known, consume only
        // grammatical words. An unknown modifier remains a restriction.
        if body.contains("工作区") {
            for token in ["工作区", "这些", "哪一步", "哪儿", "哪里", "到", "里", "中", "内"] + HomeOverviewQuery.chineseGrammar {
                body = body.replacingOccurrences(of: token, with: " ")
            }
        }
        let syntax = HomeOverviewQuery.grammar.union(HomeWorkspaceLanguage.scopeTokens)
            .union(["this", "coming", "along", "jobs"])
        return body.split { !$0.isLetter && !$0.isNumber }.allSatisfy { syntax.contains(String($0)) }
    }

    /// A navigation verb can carry a separate “what else?” clause.
    /// Every clause must still be navigation, never an extra predicate.
    var continuesListing: Bool {
        let clauses = language.text.split(whereSeparator: { ",，.。;；".contains($0) })
        guard clauses.count > 1 else { return false }
        return clauses.allSatisfy { clause in
            let part = clause.trimmingCharacters(in: .whitespaces)
            return HomeWorkspaceLanguage(part).continuation ||
                part.wholeMatch(of: /(?:继续|接着|往下)(?:说|讲|看|列)|go on|keep going/) != nil
        }
    }

    var currentObjectProgress: Bool {
        guard !quoted, !language.unsupportedFilter, !language.replyPredicate, !originVerb, !groupsByOrigin else { return false }
        let line = language.text
        return line.wholeMatch(of: /(?:它|这(?:一)?[个份项条]|那(?:一)?[个份项条])(?:现在|目前|后来|最后|的)*(?:进度|进展|情况)?(?:怎样|怎么样|如何|到哪了)了?/) != nil ||
            line.wholeMatch(of: /how(?:['’]s| is) (?:it|that one|this one) (?:going|doing|progressing)(?: now)?/) != nil ||
            line.contains(/\b(?:the|that) (?:task|job|one) i (?:asked|told|spoke) (?:about|of)\b/) &&
            !line.contains(/\b(?:from|device|project|area|yesterday)\b/)
    }
}
