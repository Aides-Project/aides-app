import Foundation

// Compatibility for the Home client and existing reviewed comparison grants.
package typealias HomeComparisonAudience = ModelInputAudience

/// Resolve restrictions on free text before the first handoff. A planner
/// is an input recipient on the whole-message route, but never on a scoped
/// comparison. These vetoes cannot grant or widen any recipient's access.
package enum ModelInputAudience {
    package static let notice = "Remove restricted notes before comparing these messages."
    package static let planningNotice = "Review the full question before sharing it with the comparison planner."

    package enum Limit { case none, planning, sharedQuestion }

    package static func isRestricted(_ question: String, planning: Bool = true) -> Bool {
        switch limit(of: question) {
        case .sharedQuestion: true
        case .planning: planning
        case .none: false
        }
    }

    /// The transport carries the original question and accepted amendments
    /// together. A quote opened on one device must not swallow a restriction
    /// from another. Check complete messages and their combined scope.
    package static func isRestricted(_ question: String, updates: [String]) -> Bool {
        guard !updates.isEmpty else { return isRestricted(question) }
        let parts = ([question] + updates).map(normalize)
        return parts.contains { limit(in: $0) != .none } || limit(in: parts.joined(separator: "\n")) != .none
    }

    /// Scope is evaluated on the question only. Neither an approved original
    /// nor the content of a quoted example can issue new instructions.
    package static func limit(of question: String) -> Limit {
        limit(in: normalize(question))
    }

    private static func normalize(_ question: String) -> String {
        var text = question.precomposedStringWithCompatibilityMapping
        text.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        // A quoted instruction is an example. A quoted role alone can
        // still be the object of an instruction outside the quotation.
        return text.lowercased()
            .replacingOccurrences(of: quotedRole, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: CloudDeliveryRestriction.quotedMaterialPattern,
                                  with: "\u{fffc}", options: .regularExpression)
    }

    private static let quotedRole = #"(?<![\p{Latin}])[“‘「『《"'\x60]\s*((?:第?[一二12](?:位|名|个|号)?)?(?:主模型|父模型|审核员|核验员|助手|子任务|子代理|执笔人|汇总者|规划者?|调度员|分派者)\s*[甲乙ab12]?|(?:the )?(?:(?:first|second|main|lead|parent) )?(?:model|reviewer|assistant|worker|checker|agent|subagent|helper|writer|coordinator|planner|dispatcher)(?: [ab12])?)\s*[”’」』》"'\x60]"#

    private static func limit(in outer: String) -> Limit {
        guard let access, let planning else { return .sharedQuestion }
        // A standalone instruction can follow a heading without terminal punctuation.
        if outer.contains(where: \.isNewline),
           outer.split(whereSeparator: \.isNewline).contains(where: { ComparisonSupplement.targetsCheckers(String($0)) }) {
            return .sharedQuestion
        }
        var excluded = Set<Recipient>()
        for part in outer.split(whereSeparator: { "。！？；.!?;".contains($0) }) {
            let clause = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let range = NSRange(clause.startIndex..., in: clause)
            if ComparisonSupplement.targetsCheckers(clause) { return .sharedQuestion }
            guard let submission = Disclosure(clause) else { return .sharedQuestion }
            excluded.formUnion(submission.excluded)
            // Preserve named, exclusive or ambiguous audiences. An entitlement
            // given to a buyer is not a note given to a reviewer.
            let assignment = submission.removingBenefits
            let target = NSRange(assignment.startIndex..., in: assignment)
            if access.contains(where: { $0.firstMatch(in: assignment, range: target) != nil }) {
                return .sharedQuestion
            }
            if planning.contains(where: { $0.firstMatch(in: clause, range: range) != nil }) {
                excluded.insert(.planner)
            }
        }
        if excluded.isEmpty { return .none }
        return excluded == [.planner] ? .planning : .sharedQuestion
    }

    private static let deny = #"(?:请勿|勿|不得|不要|不许|不准|不能|不可|禁止|不让|别|不应|不可以)\s*"#
    private static let negative = #"\b(?:do not|don['’]t|(?:must |should )?never|cannot|can['’]t|must not|mustn['’]t|should not|shouldn['’]t|may not|not to)\s+"#
    private static let read = #"(?:看到?|看见|查阅|查看|阅读|(?<!只)读到?|获知|知道|接收|收到|拿到|获取|可见|披露|告知|透露|公开|展示|分享|转发|保密)"#
    private static let see = #"\b(?:see|read|receive|view|access|know|learn|get|obtain)\b"#
    private static let disclose = #"\b(?:show|give|tell|send|reveal|share|display|forward|disclose|pass|expose|release)\b"#

    /// A viewer is not a beneficiary, a price condition or an assignment.
    /// Bind the actor to a disclosure verb, an exclusive addressee, or a
    /// private note. Keep the spans short and inside one clause.
    private static let access: [NSRegularExpression]? = {
        let parent = #"(?:主(?:模型|代理|助手)|父(?:模型|代理|任务)|协调(?:者|员|模型)|汇总(?:者|模型)|最终(?:模型|答复者))"#
        let role = #"(?:子?(?:代理|助手)|审核员|审阅者|核对(?:人|者)|核验员|审阅人|核查员|子任务|复核人)"#
        let party = #"(?:\#(parent)|\#(role)|第?[一二两12](?:位|名|份|个|号|人|方|组|条)|[甲乙](?:方|组)?|[ab]\b|s[12]|另[一外]|对方|其他|别人)"#
        let only = #"(?:只|仅|唯)(?:能|可|限|允许|准|许|供给)?\s*"#
        let note = #"(?:附(?:言|注|件)|补(?:记|充)|另附|加注|备注|私信|密语|这段|这条|下文|以下|内容|这句|\x{fffc})"#
        let reviewer = #"(?:reviewer|assistant|worker|checker|agent|subtask|reader|helper|auditor|verifier)"#
        let reader = #"(?:the )?(?:(?:first|second|one|other|another|opposite|remaining|[ab]|[12]) (?:\#(reviewer)|one|person|source)|(?:\#(reviewer)|source|team|party|person)(?: (?:of|for) (?:the )?)? ?#?(?:[ab12]|one|two|first|second)|\#(reviewer)|s[12]|b|a(?=\s*(?:[,.:;]|$|\b(?:only|alone|may|can|must|should|my|your|our|the|this|that|these|those|any|a|an|what|which|about|it)\b))|first|second|other(?=\s*[,.:;]|$)|others|anyone else|main model|parent(?: model| agent)?|coordinator|lead agent)\b"#
        let data = #"(?:note|extra|detail|supplement|addendum|message|text|comment|information|part|line|appendix|secret|this|it|following|below|\x{fffc})"#
        let patterns = [
            #"\#(deny)(?:查看|阅读|读|看)(?:另|其[他余]|对方)[^，,]{0,18}(?:资料|补充|说明|原文|备注)"#,
            #"\b\#(reviewer)s?[^,]{0,40}\b(?:see|read|receive|access) (?:just|only) (?:its|their|his|her) own\b"#,
            #"\b(?:hidden|private|secret|away) from \#(reader)"#,
            #"\#(only)(?:给|供|向|发给|交给|告诉|发送给|对|限于)(?!我)[^,，]{0,20}?\#(party)(?:的?\#(role))?\s*(?:[:，,]|$|\#(read)|开放|\#(note))"#,
            #"\#(only)(?:让|允许)?[^,，]{0,8}?\#(party)[^,，]{0,12}?\#(read)"#,
            #"\#(only)(?:把|将)[^,，]{1,24}?(?:交给|发给|给|告诉|传给)\#(party)"#,
            #"\#(party)[^,，]{0,8}?(?:专属|专看|私密|私有|私信|专用|单独可见|独享|可见[:：])"#,
            #"\#(deny)(?:再)?(?:让|向|给|对|告诉|交给|转给|发给)?[^,，]{0,12}?\#(party)[^,，]{0,16}?\#(read)"#,
            #"\#(deny)(?:告诉|转给|发给|透露给|给)[^,，]{0,10}?\#(party)"#,
            #"\#(party)[^,，]{0,12}?\#(deny)(?:互相|相互)?\#(read)"#,
            #"(?:向|对)\#(party)[^,，]{0,12}?保密"#,
            // Without an explicit subject, a ban on reading the next
            // note cannot be confined to one phase. A named planner
            // immediately governing the verb is handled by planning.
            #"(?<!规划者)(?<!规划员)(?<!规划器)(?<!规划模型)\#(deny)(?:互相|交叉)?(?:读|看|接收|共享|泄露|透露)[^,，]{0,16}?\#(note)"#,
            #"(?:第一|第二|[甲乙]|s[12])(?:份|位|方|条)?(?:另附|私附|的私密补充)"#,
            #"\#(parent)\#(only)(?:收|能收|拿|得|看)[^,，]{0,12}?(?:结论|判断|结果|摘要)"#,
            #"\b(?:for|to|with|by)\s+\#(reader)(?:['’]s (?:eyes|use))? (?:only|alone|exclusively)\b"#,
            #"\b(?:only|exclusively|solely|just) (?:for |to |with |by |let )?\#(reader)(?: (?:can |may |should |must |is to )?\#(see)|[^,.]{0,24}?\#(data)\b|[:，,]|$)"#,
            #"\#(disclose) (?:only|just|exclusively) (?:to )?\#(reader)"#,
            #"\b(?:only|just|exclusively) \#(disclose)[^,]{0,48}?\b(?:with|to) \#(reader)"#,
            #"\b\#(reader)(?:['’]s)? (?:eyes only|alone (?:may|can)|private (?:note|message)|confidential)\b"#,
            #"(?:^|[:,]\s*)\#(reader) only\s*(?=[:，,]|$)"#,
            #"\b\#(reviewer)s? only (?:(?:may|can|must) )?\#(see)"#,
            #"\#(negative)\#(disclose)[^,]{0,64}?\b\#(reader)"#,
            #"\#(negative)(?:let|allow) \#(reader)[^,]{0,36}?\#(see)"#,
            #"\b\#(reader) \#(negative)\#(see)"#,
            #"\b(?:hide|withhold|keep)\b[^,]{0,64}?\b(?:from|out of|away from) \#(reader)"#,
            #"\b(?:private|confidential|secret) (?:\#(data) )?(?:for|to) \#(reader)"#,
            #"\b\#(data) (?:only |just )?(?:for|to) \#(reader)\s*[:，,]"#
        ]
        return try? patterns.map { try NSRegularExpression(pattern: $0) }
    }()

    /// A separate planning submission only needs this veto when it would
    /// include the user's text. Structured comparisons use fixed metadata.
    private static let planning: [NSRegularExpression]? = {
        let phase = #"(?:规划|计划阶段|分派|派发|分配任务|分工时|分工前|决定是否分工)"#
        let use = #"(?:\#(read)|带上|附带|附上|包含|包括|使用|用到|传入|传递|发送|出现|放入|加入|交给|给)"#
        let plan = #"\b(?:planner|planning|delegation|task assignment|(?:divid|assign|delegat|distribut|splitt)(?:e|ing) (?:the )?(?:(?:two|other|first|second) )?(?:work|jobs|tasks))\b"#
        let exclude = #"(?:\#(negative)(?:\#(see)|\#(disclose)|include|use|attach|mention|put|add|pass)|\b(?:exclude|hide|withhold|omit|leave out|keep out)\b|\b(?:keep|leave)\b[^,]{0,48}?\b(?:out|from|hidden)\b)"#
        let patterns = [
            #"\#(deny)[^,，]{0,24}(?:用于|参与|放入|纳入|交给|传给|发给)\#(phase)"#,
            #"\#(phase)[^,，]{0,18}?\#(deny)[^,，]{0,12}?\#(use)"#,
            #"\#(deny)[^,，]{0,18}?\#(phase)[^,，]{0,12}?\#(use)"#,
            #"\#(deny)[^,，]{0,18}?\#(use)[^,，]{0,18}?\#(phase)"#,
            #"\#(plan)[^,]{0,52}?\#(exclude)"#,
            #"\#(exclude)[^,]{0,64}?\#(plan)"#
        ]
        return try? patterns.map { try NSRegularExpression(pattern: $0) }
    }()
}
