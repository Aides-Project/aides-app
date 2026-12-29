import Foundation

/// Ordering is an independent restriction on reading. A binding, title, or
/// model-proposed selector cannot resolve a decision reserved to the user.
enum ReadOrder {
    private static let read = #"\b(?:look(?:ing)?(?:\s*up)?|check(?:ing)?|read(?:ing)?|open(?:ing)?|fetch(?:ing)?|access(?:ing)?|search(?:ing)?|retriev(?:e|ing)|inspect(?:ing)?|query(?:ing)?|us(?:e|ing) (?:a |the )?tools?)\b"#
    private static let inspect = #"(?:查[询看]?|检索|搜(?:索)?|读(?:取)?|打开|访问|核对|看)"#
    private static let decision = #"\b(?:ask|wait|choos(?:e|ing)|pick|select|decide|confirm|approve|permission|go-ahead|approval|confirmation|(?:check|clarify)\s+with\s+(?:me|us))\b"#
    private static let consult = #"(?:问我|问清|等我|让我|(?:跟|向|和)我确认|确认我|我(?:来)?(?:选|确认|批准|同意|点头))"#

    // The object of "before" matters. Waiting before changing a record
    // does not postpone an independent request to inspect it.
    static func pending(_ direct: String) -> Bool {
        let text = direct.lowercased()
        guard text.contains(/\b(?:before|first|until|wait|then|hold|after)\b|先|前|再|才|等|待/) else { return false }
        for part in text.split(whereSeparator: { ".!?。！？".contains($0) }) {
            let clause = String(part)
            func found(_ pattern: String) -> Bool {
                clause.range(of:pattern,options:.regularExpression) != nil
            }
            if found(#"^\s*(?:please\s+)?hold off\s*$"#) { return true }
            if let user = clause.range(of:decision, options:.regularExpression) {
                if found(#"\bbefore\s+(?:you\s+)?(?:start(?:ing)?\s+)?"# + read) { return true }
                let remainder = String(clause[user.upperBound...])
                if remainder.range(of:#"\bthen\s+"# + read,options:.regularExpression) != nil { return true }
                if found(#"^\s*(?:please\s+)?(?:wait\s+for\s+(?:me|us|my|our)\b|first[,\s]+\#(decision))"#) ||
                   (found(#"^\s*(?:please\s+)?\#(decision)"#) && remainder.contains(/\bfirst\b/)) { return true }
                if found(read + #".{0,96}\b(?:until|after)\s+(?:i|we|my|our)\b"#) { return true }
            }
            if let user = clause.range(of:consult, options:.regularExpression) {
                let remainder = String(clause[user.upperBound...])
                if remainder.range(of:#"(?:再|才(?:能|可以)?)(?:动手|去|来|进行)?"# + inspect,
                                   options:.regularExpression) != nil { return true }
                if found(inspect + #"[^，,；;\n]{0,96}(?:之前|前[，,\s]|前先)"#) { return true }
                if found(#"^\s*(?:请)?(?:先|等|待)\#(consult)"#) { return true }
            }
        }
        return false
    }

    // Only split off an explicit question about a later step. The prefix
    // must still independently authorize a *single* exact field or existence
    // check. No part of this suffix may supply its source, field or literal.
    static func beforeFollowUp(_ raw: String) -> String? {
        guard raw.utf8.count <= 768 else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = text.trimmingCharacters(in: CharacterSet(charactersIn:"。.!！？?").union(.whitespacesAndNewlines))
        guard let split = end.lastIndex(where: { ".!?;。！？；\n".contains($0) }) ??
                end.lastIndex(where: { ",，".contains($0) }) else { return nil }
        let suffix = end[end.index(after:split)...].trimmingCharacters(in:.whitespaces).lowercased()
        guard !suffix.isEmpty, suffix == RecallPolicy.direct(suffix) else { return nil }
        let prefix = end[..<split].trimmingCharacters(in:.whitespaces)
        guard !prefix.isEmpty else { return nil }

        // Require an explicit order marker and a subordinate question, in
        // either order. No additional sentence, conditional grant, source,
        // or command is consumed as part of that question.
        let after = #"(?:after(?:wards?| that| (?:you )?(?:have )?(?:the check|checked|read|checking|reading|looking (?:this |it )?up)(?: it)?)|once done|(?:and )?then)"#
        let question = #"ask(?: me| us)?(?: (?:if|whether) (?:to (?:continue|proceed)|(?:i|we) (?:want|need) [a-z ]{1,64}|(?:it|the [a-z_]+) (?:looks|makes|is|still) [a-z ]{1,48})| what to do next)?"#
        let completed = #"(?:\#(inspect)|确认)(?:完|到)(?:之|以)?后?"#
        let follow = #"(?:再|然后)?问我(?:还)?(?:(?:是否|要不要|需不需要)[\p{Han}]{1,24}|接下来怎么做)?"#
        func whole(_ pattern: String) -> Bool {
            suffix.range(of:"\\A(?:\(pattern))\\z",options:.regularExpression) != nil
        }
        if whole(#"\#(after),? (?:please )?\#(question)|\#(question) \#(after)"#) {
            guard !suffix.contains(/\b(?:before|unless|until|instead|but|only|except|without|not|never|and|also|another|from|in|using)\b/) else { return nil }
        } else if whole(#"\#(completed)[，,]?\#(follow)"#) {
            guard !suffix.contains(/不要(?:查|读)|之前|才能|别|禁止|只用|改为|清单|项目|账号|工作区|名为|标题/) else { return nil }
        } else { return nil }
        return prefix
    }
}

