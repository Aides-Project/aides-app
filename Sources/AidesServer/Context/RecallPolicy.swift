import Foundation

/// A user can narrow the turn before any catalogs or prior replies are
/// assembled. An excerpt, method, planner or tool response never sets this.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded, selectedOnly

    var excludesHistory: Bool { self == .excluded || self == .selectedOnly }

    static func direct(_ text: String) -> String {
        let quotes = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|(?<![A-Za-z])'[^']*'|\x60[^\x60]*\x60"#
        return text.replacingOccurrences(of:quotes,with:" ",options:.regularExpression)
    }

    init(_ text: String) {
        func matches(_ pattern: String, in value: String) -> Bool {
            value.range(of:pattern,options:[.caseInsensitive,.regularExpression]) != nil
        }
        let subject = #"(?:记忆|过去的?信息|以前的记录|历史记录|\b(?:memor(?:y|ies)|(?:(?:my|saved) notes?|saved facts?)|(?:prior|previous) (?:information|context|notes?)|history)\b)"#
        let veto = #"(?:不要|不许|不用|不必|禁止|请勿|别|无需|忽略|不使用|\b(?:do not|don['’]t|never|without|no|ignore)\b)"#
        let material = #"\s*(?:(?:这[份个些张]|本次|本|我发的|以下)\s*)?(?:(?:所选|选[择中])的?(?:材料|资料|附件|文档|文件)|附件|文档|文件)"#
        let english = #"(?:documents?|files?|attachments?|selection|selected (?:material|sources?))\b"#
        let only = #"(?:只|仅)(?:能|可)?(?:限于?|以|用|使用|按|根据|依据|概括|看|查看|读|总结|参考|分析|核对|基于)"# + material +
            #"|以"# + material + #"\s*(?:作)?为唯一(?:来源|依据)|\b(?:(?:only|just|solely|exclusively)\s+(?:(?:use|using|from|in|on|summarize|analyze|the|this|my|these|attached|selected)\s+){0,5}"# +
            english + #"|"# + english + #"\s+(?:only|alone|in isolation|as (?:the )?(?:sole|only) source)\b)"#
        let compare = #"(?:结合|沿用|对照|根据|参照)(?:本?项目的?|我[们的]*)?(?:记忆|上次|之前|以往|已保存)|\b(?:using|use|apply|against|with|compare to)\s+(?:(?:my|our|the|project)\s+)*(?:saved|prior|previous|last|memor(?:y|ies))\b"#
        let direct = Self.direct(text)
        // Scope belongs to a direct positive clause. "Do not only use
        // the attachment" is a comparison, not a restriction.
        let affirmative = direct.replacingOccurrences(
            of:veto + #"\s*(?:仅仅|仅|只|(?:use |read |look at )?(?:only|just))"#,
            with:" ",options:[.regularExpression,.caseInsensitive])
        let help = #"^\s*(?:(?:请问)?(?:如何|怎样|怎么)\s*(?:只|仅)|how (?:can|do|would) (?:i|we) (?:use only|only use)\b)"#
        if matches(only,in:affirmative) && !matches(help,in:affirmative) {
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

/// The message can narrow the sources for a turn. The caller's explicit
/// selection and the existing grants are still verified independently.
enum LookupScope: String, Codable, Sendable {
    case standard, noMethods, noDiscovery, noDocuments, noTools, messageOnly

    var canDiscover: Bool { self == .standard || self == .noMethods }
    var permitsMethod: Bool { self != .noMethods && self != .noTools && self != .messageOnly }

    init(_ original: String) {
        let direct = RecallPolicy.direct(original)
        let text = direct.lowercased()
        func has(_ pattern: String) -> Bool { text.range(of:pattern,options:.regularExpression) != nil }
        let veto = #"(?:禁止|不(?:允许|要|可|准|得|用|必)|请勿|别|无需|\b(?:do not|don['’]t|never|without|no)\b)\s*"#
        let determiner = #"(?:(?:any|a|the|my|our|your)\s+|任何|我的|其他|这些)?\s*"#
        let use = #"(?:(?:(?:us(?:e|ing)|call(?:ing)?|invok(?:e|ing)|run(?:ning)?)\s+)|使用|用|调(?:用)?|执行)?"#
        let lookup = #"(?:(?:查[询找阅看]?|检索|搜索|打开|读[取]?|访问)\s*|\b(?:look(?:ing)? up|search(?:ing)?|check(?:ing)?|open(?:ing)?|read(?:ing)?|access(?:ing)?)\s+)"#
        let restriction = veto + use + #"\s*"# + determiner
        let assets = #"(?:资料库|知识库|文件|文档|材料|\b(?:library|files?|documents?)\b)"#
        let method = #"(?:技能|skills?\b)"#
        let tools = #"(?:工具|组件|tools?\b|components?\b)"#
        let exclusive = #"(?:只|仅)(?:用|以|使用|根据|按|看|基于)(?:我发的?|这|本)(?:一?条|则)(?:消息|信息|提供|内容)|\b(?:use only|only use|based solely on|using only) (?:this|the current) message\b"#
        if has(exclusive), !has(veto + #"(?:只|仅|use only|only use)"#) {
            self = .messageOnly
        } else if has(restriction + tools) || has(veto + lookup + #"(?:anything\b|任何)"#) ||
            has(restriction + method + #"\s*(?:或|和|or |and )"# + tools) {
            self = .noTools
        } else if has(veto + "(?:" + lookup + "|" + use + ")" + determiner + assets) {
            self = .noDocuments
        } else if has(restriction + method) {
            self = .noMethods
        } else if has(#"^\s*(?:如何|怎么|怎样|how (?:can|do|would) (?:i|we) )\s*(?:使用|调用|use |call )"# + determiner + "(?:" + method + "|" + tools + ")") {
            self = .noDiscovery
        } else if direct != original,
                  has(#"\b(?:translate|rephrase|paraphrase|example|repeat|quote)\b|翻译|复述|示例|引文"#),
                  !has(lookup + determiner + assets) {
            self = .noDiscovery
        } else {
            self = .standard
        }
    }
}
