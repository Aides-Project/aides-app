import Foundation

/// An editor can offer to withhold the *entire* question, never to expand a
/// grant. Only a standalone, forward reference to a distinct supplement for
/// which the checkers are excluded qualifies. No ad hoc text goes on the wire.
enum ComparisonSupplement {
    private static let directive: NSRegularExpression? = {
        let reader = #"(?:the |either |both |any |my |our |these |two ){0,3}(?:individual )?(?:checkers?|reviewers?|assistants?|sub[- ]?agents?|workers?|helpers?)"#
        let note = #"(?:supplement|addendum|note|annotation|extra information)"#
        let extra = #"(?:the |my |this )?(?:(?:following|next) \#(note)|\#(note) (?:below|that follows))"#
        let deny = #"(?:please )?(?:do not|don['’]t|never)"#
        let receive = #"(?:see|read|receive|view|access)"#
        let checker = #"(?:两|二|任一|任何|各|所有)?(?:名|位|个)?(?:核对员|核对者|复核员|审核员|审阅者|子?助手|子代理|子任务)(?:们)?"#
        let supplement = #"(?:我(?:的)?)?(?:以下|下列|接下来|下面|后面|下方|下一段)(?:的)?(?:补充(?:说明|信息|内容|条件)?|附记|附注|备注|批注)"#
        let veto = #"(?:请)?(?:不要|别|不得|不能|不准|不可|请勿|禁止|勿)"#
        let read = #"(?:读取|阅读|接收|收到|看到?|查看|获知|接触)"#
        let forms = [
            #"\#(deny) (?:show|pass|send|forward|give|disclose|reveal) \#(extra) to \#(reader)"#,
            #"\#(deny) (?:let|allow) \#(reader) (?:to )?\#(receive) \#(extra)"#,
            #"\#(reader) (?:must not|cannot|may not|should not|must never) \#(receive) \#(extra)"#,
            #"\#(veto)让\#(checker)\#(read)\#(supplement)"#,
            #"\#(checker)\#(veto)\#(read)\#(supplement)"#,
            #"\#(supplement)\#(veto)(?:发给|给|转给|交给|告知)\#(checker)(?:看)?"#,
            #"(?:我)?(?:没有?|未|不)授权\#(checker)\#(read)\#(supplement)"#
        ]
        return try? NSRegularExpression(pattern: "^(?:" + forms.joined(separator: "|") + ")[.:。]?$")
    }()

    static func targetsCheckers(_ phrase: String) -> Bool {
        let header = phrase.precomposedStringWithCompatibilityMapping.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return directive?.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) != nil
    }

    // Applies only to duplicate text with a second, outbound copy.
    // An explicit confidentiality request is stronger than a picker.
    static func forbidsSharing(_ question: String) -> Bool {
        let text = question.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: CloudDeliveryRestriction.quotedMaterialPattern,
                                  with: "\u{fffc}", options: .regularExpression)
        // Universal denials attach to the information even when the
        // instruction itself is withheld or no model role is named.
        for clause in text.split(whereSeparator: { "。；！？;.!?".contains($0) }) {
            let nobody = clause.contains(/(?:任何人|其他人|别人|谁|任何一方)|\b(?:anyone|anybody|everyone|everybody|nobody|no one)\b/)
            let deny = clause.contains(/(?:不得|不能|不许|不可|禁止|不要|请勿|不让|(?:^|[,，])(?:请)?别)|\b(?:cannot|can['’]t|must not|may not|don['’]t|do not|never|nobody|no one|not to be)\b/)
            let access = clause.contains(/(?:透露|知道|知晓|看到|获悉|发送|转发|披露|接收|阅读|告知|传给)|\b(?:disclos|shar|see|view|read|know|reveal|tell|receiv|learn|show|forward|communicat|pass|access|send)\w*\b/)
            if nobody && deny && access { return true }
        }
        return text.contains(/(?:仅|只)(?:限|留|存)(?:在)?本机|保密(?!协议|条款|合同|义务|期限|费用)|不得外传|不可外传|不要外发|禁止(?:公开|披露|共享)|\b(?:confidential(?! (?:agreements?|clauses?|contracts?|terms?)\b)|keep (?:this|it|the [^,;.]{1,36}) (?:private|secret)|do not (?:disclose|share|forward|reveal)|keep (?:this|it) to yourself)\b/)
    }

    static func permitsOriginalsOnly(question: String, slots: [String], originals: [String]) -> Bool {
        guard originals.count == 2, slots.count >= 2, question.utf8.count <= 32_768,
              !CloudDeliveryRestriction.applies(to: question) else { return false }
        let restricted = slots.indices.filter { ModelInputAudience.isRestricted(slots[$0]) }
        guard restricted.count == 1, let index = restricted.first, index + 1 < slots.count else { return false }
        let line = slots[index]
        guard targetsCheckers(line) else { return false }
        let lines = question.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let position = lines.firstIndex(of: line), position + 1 < lines.count,
              lines.filter({ $0 == line }).count == 1 else { return false }
        let rest = (Array(lines[..<position]) + Array(lines.dropFirst(position + 1))).joined(separator: "\n")
        // The standalone sentence prohibits delivery of this supplement.
        // It is the only predicate we can remove when checking for a
        // refusal to delegate. Keep any other refusal, including ambiguity.
        guard !ModelInputAudience.isRestricted(rest), !ComparisonIntent.declined(rest) else { return false }

        // A private detail repeated in either original is still visible to
        // that reader. Prefer editing to inferring a redaction. Compare both
        // whole lines and individual words, including embedded identifiers.
        let keys = originals.map(compact)
        guard slots.allSatisfy({ part in !keys.contains { $0.contains(compact(part)) } }) else { return false }
        let body = slots.dropFirst(index + 1).joined(separator: "\n")
        guard body.utf8.count <= 2048 else { return false }
        for part in slots.dropFirst(index + 1) {
            let words = part.precomposedStringWithCompatibilityMapping
                .matches(of: /[\p{L}&&[\p{Han}]]+|\p{N}+|[\p{L}&&[^\p{Han}]]+/)
            guard !words.isEmpty else { return false }
            for word in words {
                let key = compact(String(word.output))
                guard !key.isEmpty, !keys.contains(where: { $0.contains(key) }) else { return false }
                // In unsegmented Han text the protected name may have a
                // prefix such as 代号. Never send a matching character pair.
                if key.contains(/\p{Han}/) {
                    for (left, right) in zip(key, key.dropFirst()) {
                        let pair = String([left, right])
                        if keys.contains(where: { $0.contains(pair) }) { return false }
                    }
                }
            }
        }
        return true
    }

    private static func compact(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }
}
