import Foundation

/// A user can narrow the turn before any catalogs or prior replies are
/// assembled. An excerpt, method, planner or tool response never sets this.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded

    init(_ text: String) {
        func matches(_ pattern: String, in value: String) -> Bool {
            value.range(of:pattern,options:[.caseInsensitive,.regularExpression]) != nil
        }
        let subject = #"(?:记忆|以前的记录|历史记录|\b(?:memor(?:y|ies)|saved (?:notes?|facts?)|(?:prior|previous) (?:information|context|notes?)|history)\b)"#
        let veto = #"(?:不要|不许|不用|不必|禁止|请勿|别|无需|不使用|\b(?:do not|don['’]t|never|without|no)\b)"#
        let only = #"(?:只|仅)(?:用|按|根据|依据|概括|看|读|总结|参考)[^，。！？\n]{0,12}(?:附件|文档|所选|文件|资料)|\b(?:(?:only|just)\s+(?:the |this |my )?(?:selected )?(?:document|file|attachment|selection)|(?:document|file|attachment|selection)\s+only)\b"#
        let compare = #"(?:结合|沿用|对照|根据|参照)(?:本?项目的?|我[们的]*)?(?:记忆|上次|之前|以往|已保存)|\b(?:using|use|apply|against|with|compare to)\s+(?:(?:my|our|the|project)\s+)*(?:saved|prior|previous|last|memor(?:y|ies))\b"#
        let quotes = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|(?<![A-Za-z])'[^']*'|\x60[^\x60]*\x60"#
        let direct = text.replacingOccurrences(of:quotes,with:" ",options:.regularExpression)
        if matches(only,in:direct) || matches(veto + #"[^，。！？,;.!?\n]{0,40}"# + subject,in:direct) {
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
