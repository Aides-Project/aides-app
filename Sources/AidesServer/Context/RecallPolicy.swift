import Foundation

/// A user can narrow the turn before any catalogs or prior replies are
/// assembled. An excerpt, method, planner or tool response never sets this.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded, selectedOnly

    var excludesHistory: Bool { self == .excluded || self == .selectedOnly }

    init(_ text: String) {
        func matches(_ pattern: String, in value: String) -> Bool {
            value.range(of:pattern,options:[.caseInsensitive,.regularExpression]) != nil
        }
        let subject = #"(?:记忆|过去的?信息|以前的记录|历史记录|\b(?:memor(?:y|ies)|saved (?:notes?|facts?)|(?:prior|previous) (?:information|context|notes?)|history)\b)"#
        let veto = #"(?:不要|不许|不用|不必|禁止|请勿|别|无需|不使用|\b(?:do not|don['’]t|never|without|no)\b)"#
        let material = #"(?:所选的?(?:文档|资料|材料|文件|附件)|附件|文档|文件|选中的(?:资料|材料|文件|文档))"#
        let english = #"(?:documents?|files?|attachments?|selection|selected (?:material|sources?))\b"#
        let only = #"(?:只|仅)(?:能|可)?(?:用|使用|按|根据|依据|概括|看|读|总结|参考|分析|核对|基于)(?:这[份个些张]|本|我发的|以下)?\s*"# + material +
            #"|以\s*"# + material + #"\s*(?:作)?为唯一(?:来源|依据)|\b(?:(?:only|just)\s+(?:(?:use|using|from|in|on|summarize|analyze|the|this|my|these|selected)\s+)*"# +
            english + #"|"# + english + #"\s+(?:only|alone|as (?:the )?(?:sole|only) source)\b)"#
        let compare = #"(?:结合|沿用|对照|根据|参照)(?:本?项目的?|我[们的]*)?(?:记忆|上次|之前|以往|已保存)|\b(?:using|use|apply|against|with|compare to)\s+(?:(?:my|our|the|project)\s+)*(?:saved|prior|previous|last|memor(?:y|ies))\b"#
        let quotes = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|(?<![A-Za-z])'[^']*'|\x60[^\x60]*\x60"#
        let direct = text.replacingOccurrences(of:quotes,with:" ",options:.regularExpression)
        // Scope belongs to a direct positive clause. "Do not only use
        // the attachment" is a comparison, not a restriction.
        let affirmative = direct.replacingOccurrences(
            of:veto + #"\s*(?:仅仅|仅|只|(?:use |read |look at )?(?:only|just))"#,
            with:" ",options:[.regularExpression,.caseInsensitive])
        if matches(only,in:affirmative) {
            self = .selectedOnly
        } else if matches(veto + #"[^，。！？,;.!?\n]{0,40}"# + subject,in:direct) {
            self = .excluded
        } else if direct.utf8.count <= 2048, matches(compare,in:direct) {
            self = .compare
        } else if direct != text && matches(subject,in:text) && !matches(subject,in:direct) {
            self = .excluded
        } else {
            self = .standard
        }
    }
}
