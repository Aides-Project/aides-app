import Foundation

/// A comparison sends the whole question to the main model, even when
/// subtasks are off. No version of this grant can deliver private notes to
/// one reviewer only. This veto never chooses a recipient or rewrites input.
package enum HomeComparisonAudience {
    package static let notice = "Remove restricted notes before comparing these messages."

    package static func isRestricted(_ question: String) -> Bool {
        guard let rules else { return true }
        var text = question.precomposedStringWithCompatibilityMapping
        text.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        // Preserve the position of quoted objects ("show 'X' only to A").
        // Instructions quoted as examples do not acquire authority.
        let outer = text.replacingOccurrences(of: CloudDeliveryRestriction.quotedMaterialPattern,
                                               with: "\u{fffc}", options: .regularExpression).lowercased()
        return outer.split { "。！？；.!?;".contains($0) }.contains { part in
            let clause = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let range = NSRange(clause.startIndex..., in: clause)
            return rules.contains { $0.firstMatch(in: clause, range: range) != nil }
        }
    }

    // Bind exclusivity to an audience or a disclosure, not to an unrelated
    // operation such as ordering. Closing either of the two routes is enough.
    private static let rules: [NSRegularExpression]? = {
        let party = #"(?:第?[一二两12](?:位|名|份|个|号|人|方|组|条)|[甲乙](?:方|组)?|[ab]\b|s[12]|另[一外]|对方|其他|别人|主模型|协调者|规划者|(?:子)?助手|审阅者|核对人|子任务)"#
        let only = #"(?:只|仅|唯)(?:能|可|限|允许|准|供给)?\s*"#
        let deny = #"(?:请勿|勿|不得|不要|不许|不准|不能|不可|禁止|不让|别)\s*"#
        let see = #"(?:看(?:到|见)?|查阅|查看|阅读|读到|获知|知道|接收|可见|披露|告知|透露|公开|展示|分享|转发)"#
        let note = #"(?:附(?:言|注|件)|补(?:记|充)|另附|加注|备注|私信|密语|这段|这条|下文|以下|内容|这句|\x{fffc})"#
        let reader = #"(?:the )?(?:(?:first|second|one|other|another|opposite|remaining|[ab]|[12]) (?:reviewer|assistant|worker|checker|agent|subtask|one|person|source|reader)|(?:reviewer|assistant|worker|checker|agent|subtask|source|reader|team|party|person) ?#?[ab12]|s[12]|[ab]|first|second|other|others|anyone else|main model|planner|coordinator)\b"#
        let data = #"(?:note|extra|detail|supplement|addendum|message|text|comment|information|part|line|appendix|secret|this|it|following|below|\x{fffc})"#
        let delivery = #"(?:show|give|tell|send|reveal|share|display|forward|disclose|pass|expose|release)"#
        let access = #"(?:see|read|receive|view|access|know|learn)"#
        let negative = #"(?:do not|don['’]t|never|cannot|can['’]t|must not|mustn['’]t|should not|shouldn['’]t|may not|not to)"#
        let patterns = [
            #"\#(only)(?:给|供|向|发给|交给|告诉|发送给|对|限于|适用于)(?!我)[^,，]{0,20}?\#(party)"#,
            #"\#(only)(?:让|允许)?[^,，]{0,8}?\#(party)[^,，]{0,12}?\#(see)"#,
            #"\#(party)[^,，]{0,8}?(?:专属|专看|私密|私有|私信|专用|单独可见|独享|可见[:：])"#,
            #"\#(deny)(?:再)?(?:让|向|给|对|告诉|交给|转给|发给)?[^,，]{0,12}?\#(party)[^,，]{0,16}?\#(see)"#,
            #"\#(deny)(?:告诉|转给|发给|透露给|给)[^,，]{0,10}?\#(party)"#,
            #"\#(party)[^,，]{0,6}?\#(deny)(?:互相|相互)?\#(see)(?:[^,，]{0,16}?\#(note)|[,:，：]|$)"#,
            #"\#(deny)(?:互相|交叉)?(?:读|看|接收|共享|泄露|透露)[^,，]{0,16}?\#(note)"#,
            #"(?:第一|第二|[甲乙]|s[12])(?:份|位|方|条)?(?:另附|私附|的私密补充)"#,
            #"\b(?:for|to|with|by)\s+\#(reader)(?:['’]s (?:eyes|use))? (?:only|alone|exclusively)\b"#,
            #"\b(?:only|exclusively|solely|just) (?:for |to |with |by |let )?\#(reader)(?: (?:can |may |should |must |is to )?\#(access)\b|[^,.]{0,24}?\#(data)\b|[:，,]|$)"#,
            #"\b\#(delivery) (?:only|just|exclusively) (?:to )?\#(reader)"#,
            #"\b(?:only|just|exclusively) \#(delivery)\b[^,]{0,48}?\b(?:with|to) \#(reader)"#,
            #"\b\#(reader)(?:['’]s)? (?:eyes only|only|alone (?:may|can)|private (?:note|message)|confidential)\b"#,
            #"\b\#(negative) \#(delivery)\b[^,]{0,64}?\b\#(reader)"#,
            #"\b(?:\#(negative) (?:let|allow) \#(reader)|\#(reader) \#(negative)) (?:to )?\#(access)\b"#,
            #"\b(?:hide|withhold|keep)\b[^,]{0,64}?\bfrom \#(reader)"#,
            #"\b(?:private|confidential|secret) (?:\#(data) )?(?:for|to) \#(reader)"#,
            #"\b\#(data) (?:only |just )?(?:for|to) \#(reader)\s*[:，,]"#
        ]
        return try? patterns.map { try NSRegularExpression(pattern: $0) }
    }()
}
