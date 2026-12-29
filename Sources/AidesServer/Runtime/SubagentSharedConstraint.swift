import Foundation

extension SubagentMessage {
    /// Only whole, bounded constraints can be shared from the end of the last
    /// source. An imperative inside a document does not change its audience.
    static func isSharedConstraint(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?。！？；;")))
            .lowercased()
        guard (1...300).contains(text.utf8.count) else { return false }
        if text.wholeMatch(of: /(?:shared|common|overall|combined|total|our) (?:all-in )?(?:budget|cap|limit)(?: is| of|:| =)? *(?:usd|eur|gbp|rmb|cny|[$€£¥])? *[0-9][0-9,.]*(?: *(?:usd|eur|gbp|rmb|cny|dollars|euros|yuan))?/) != nil ||
            text.wholeMatch(of: /(?:we|(?:our|the) (?:team|client|customer|buyer)) (?:needs?|requires?|must have) (?:at least |at most |no more than |a minimum of |a maximum of )?[0-9][0-9,.]*(?: [a-z]{1,20})?/) != nil ||
            text.wholeMatch(of: /(?:共同预算|总预算|总上限|共同上限|统一预算)(?:为|是|最多|不超过|[:：=])? *[¥￥$]? *[0-9][0-9,.]*(?: *[万千]?(?:美|欧)?元)?/) != nil ||
            text.wholeMatch(of: /(?:我们|我方|团队|客户)(?:需要|要求)?(?:至少|最多|不超过) *[0-9]+ *[份个件台张套人条]/) != nil ||
            text.wholeMatch(of: /(?:请)?(?:最多|只|仅)(?:输出|列出|显示|给出) *[0-9一二三四五六七八九十]+ *[行条项句字]/) != nil ||
            text.wholeMatch(of: /(?:请)?(?:不要|禁止|不得)(?:下单|写入|购买|修改|发送|执行|联系供应商)/) != nil {
            return true
        }
        // Output formatting can describe the requested comparison. Reject
        // free-form text, identifiers, addresses and amounts in that slot.
        guard text.contains(/^(?:compare|give|show|report|identify|return|which|summari[sz]e|do not)\s/) else { return false }
        let allowed: Set<Substring> = [
            "compare", "show", "give", "report", "identify", "return", "which", "summarize", "summarise",
            "do", "not", "buy", "anything", "write", "place", "order", "send", "contact", "vendors",
            "the", "a", "an", "and", "all", "in", "to", "for", "each", "both", "original", "their",
            "rates", "ratios", "arithmetic", "fractions", "percentages", "percent", "proportions", "sold",
            "rounded", "nearest", "whole", "decimal", "places", "branch", "performed", "better", "best",
            "offers", "quotes", "results", "prices", "costs", "totals", "after", "tax", "recommendation",
            "flag", "exception", "exceptions", "differences", "conflicts", "evidence", "calculations"
        ]
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).allSatisfy { allowed.contains($0) }
    }
}
