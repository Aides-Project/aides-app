import Foundation

/// A veto only. A non-match says nothing about source access, the extra
/// budget, or whether the model should propose any work.
enum DelegationIntent {
    static func declined(_ raw: String) -> Bool {
        let text = raw.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            // A contraction inside a curly quotation is not its closing mark.
            .replacingOccurrences(of: #"(?<=[a-z])’(?=[a-z])"#, with: "'", options: .regularExpression)
            .replacingOccurrences(of: #"[‐‑–]"#, with: "-", options: .regularExpression)
        let direct = RecallPolicy.direct(text, quoteMarker: " \u{fffc} ")
        return direct.split(whereSeparator: { $0.isNewline || ",。.!?;".contains($0) }).contains { part in
            let clause = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !clause.isEmpty else { return false }
            if TitleReadIntent.declinesHelpers(clause) { return true }
            // An assistant can be the subject of a prohibited external act.
            // Mask only that predicate, then check the rest for a separate veto.
            let remaining = clause.replacingOccurrences(of: actionBan, with: " ", options: .regularExpression)
            return remaining.range(of: refusal, options: .regularExpression) != nil
        }
    }

    private static let actor = #"(?:sub[- ]?(?:agent|task)s?|agents?|assistants?|helpers?)\b"#
    private static let count = #"(?:(?:any|a|an|one|two|the|my|these|our|other|more|another|additional|extra|new|outside|separate|parallel|ai|[0-9]+) ){0,4}"#
    private static let negative = #"\b(?:no|not|never|without|avoid|don't|do not|must not|should not|can't|cannot|stop) "#
    private static let actorZH = #"(?:子助手|助手|子代理|智能体|代理人|子任务|sub-?agents?)"#
    // 别 in 分别 is not a negation, even immediately before 让 or 请.
    private static let negativeZH = #"(?:不(?:要|用|准|得|许|需要?|必|允许|希望|想)|禁止|避免|(?<![分个特区辨鉴识差性告类])别|勿|无需)"#

    private static let actionBan: String = {
        let write = #"(?:plac(?:e|ing) (?:an? |the |any )?orders?|order(?:ing)?|buy(?:ing)?|purchas(?:e|ing)|pay(?:ing)?|send(?:ing)?|email(?:ing)?|submit(?:ting)?|writ(?:e|ing)|edit(?:ing)?|delet(?:e|ing)|modif(?:y|ying)|chang(?:e|ing))\b"#
        let predicate = #"(?:may |can |should |is allowed to |are allowed to |to |from |for |in |actually ){0,2}"#
        let subject = #"(?:let |ask |have |allow |tell |use |involve |involving )?"#
        let writeZH = #"(?:下[订]?单|订购|购买|支付|付款|转账|提交|发送|发邮件|写入|改写|修改|删除|执行操作)"#
        let subjectZH = #"(?:再)?(?:让|请|叫|允许|要求|指派|委派|委托|由)(?:任何|其他|这|[一二两三0-9][位个]?){0,3}"#
        return negative + subject + count + actor + " " + predicate + write + "|" +
            negativeZH + subjectZH + actorZH + #"(?:直接|自行|代我|替我|代表我|帮我|去){0,3}"# + writeZH
    }()

    private static let refusal: String = {
        let request = #"(?:use|using|ask|asking|involve|involving|call|calling|consult|consulting|engage|engaging|enlist|enlisting|bring in|bringing in|contact|invite|hire|let|have|start|open|spawn|launch|create|run|any|want|need to|to)"#
        let work = #"(?:delegat\w*|parallel\w*|work in parallel|split (?:this|it|the (?:task|work))\b)"#
        let reject = negative + "(?:" + request + " ){0,3}" + count + "(?:" + actor + "|" + work + #"\b)"#
        let privateWork = #"\b(?:work|answer|respond|do (?:it|this)|handle (?:it|this)) (?:alone|solo|yourself|on your own)\b"#
        let selfCheck = #"\b(?:look in|check|search) .{1,112} yourself for (?:the )?exact title\b"#
        let sharing = negative + #"(?:share|send|pass|forward|give) .{0,72}(?:with|to) "# + count + actor
        let rejectZH = negativeZH + #".{0,12}?(?:分工|委派|分派|并行|拆分|"# + actorZH + ")"
        let ownZH = #"(?:自己|独自|单独|你一人|你一个人)(?:回答|完成|处理|核对|检查|比较|做)"#
        return [reject, privateWork, selfCheck, sharing, rejectZH, ownZH].joined(separator: "|")
    }()
}
