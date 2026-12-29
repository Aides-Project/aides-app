import AidesCore
import Foundation

/// A question can identify an owner and a property separately. A shared
/// substring (or even the longest repeated one) need not identify either.
/// This address is local to one question and is never added to its text.
struct PersonalChoice {
    let owner: String
    let property: String
    private let english: Bool
    let hasContiguousAddress: Bool

    init?(_ question: String) {
        let clause = question.prefix { !"?？。.;；!\n".contains($0) }
        if let m = clause.wholeMatch(of: /(?:what|which) ([a-z-]+(?: [a-z-]+){0,5}) did (?:i|we) (?:(?:personally|finally|ultimately) )?(?:choose|select|pick|settle on|decide on) for (?:the )?([a-z-]+(?: [a-z-]+){1,6})/.ignoresCase()) {
            owner = m.2.lowercased()
            property = m.1.lowercased()
            english = true
        } else if let m = clause.wholeMatch(of: /我(?:们)?(?:最后|最终)?(?:给|为)(\p{Han}{2,18}?)(?:选定|决定|定|选)的(\p{Han}{2,12}?)(?:是)?(?:什么|哪一个|哪个)/) {
            owner = String(m.1)
            property = String(m.2)
            english = false
        } else if let m = clause.wholeMatch(of: /(\p{Han}{2,16})的(\p{Han}{2,12})[，,](?:最后|最终)?我(?:本人|们|亲自)?(?:选定|决定|定|选)的(?:是)?(?:什么|哪一个|哪个)/) {
            owner = String(m.1)
            property = String(m.2)
            english = false
        } else { return nil }
        hasContiguousAddress = !english && clause.contains(owner + "的" + property)
        guard !owner.contains(property), !property.contains(owner),
              !owner.contains(/[和与或]|\b(?:and|or)\b/), !property.contains(/[和与或]|\b(?:and|or)\b/) else { return nil }
    }

    enum Role { case change, alternatives, uncertain, unrelated }

    // Replace a literal only after verifying a whole named relationship.
    // Preserve modifiers (e.g. two events at the same place), and reject
    // a second owner or column. A request for options is not an adoption.
    func role(_ text: String, answer: String) -> Role {
        let line = text.lowercased()
        guard line.contains(owner) else { return .unrelated }
        guard line.contains(property) else { return unresolvedDisposition(text) ? .uncertain : .unrelated }
        guard text.utf8.count <= 512, RecallPolicy.direct(text) == text,
              !TurnOmission.hasNegativeScope(text), !line.contains(/[<>]/),
              !line.contains(/如果|假如|假设|据说|转述|例如|写道|原话|\b(?:if|unless|suppose|assuming|said|wrote|reported)\b/) else { return .uncertain }
        let marked = line.replacingOccurrences(of: owner, with: "<o>").replacingOccurrences(of: property, with: "<p>")
        guard marked.filter({ $0 == "<" }).count == 2 else { return .uncertain }
        let address = marked.replacingOccurrences(of: "<p> for the <o>", with: "<a>")
            .replacingOccurrences(of: "<p> for <o>", with: "<a>")
            .replacingOccurrences(of: "<o>的<p>", with: "<a>")
            .replacingOccurrences(of: "<o>，<p>", with: "<a>")
        if english {
            // A qualified owner is a distinct address. Do not acquire
            // either its own value or an extra witness from that match.
            if address.wholeMatch(of: /(?:change|switch|set) (?:the )?<a> [a-z-]+(?: [a-z-]+){0,3} to [a-z-]+[.!]?/) != nil {
                return .unrelated
            }
            if address.wholeMatch(of: /(?:my|our) (?:confirmed |final )?(?:choice|decision|selection) for (?:the )?<a> is [a-z-]+(?: [a-z-]+){0,4}[.!]?(?: (?:hold off on acting|do not act yet|planning only)[.!]?)?/) != nil ||
                address.wholeMatch(of: /for (?:the )?<o>, (?:i|we)(?:'ve| have)? (?:chose|picked|selected|settled on) [a-z-]+(?: [a-z-]+){0,4} (?:for|as) (?:the )?<p>[.!]?(?: (?:planning only|do not act yet|(?:do not|don't) contact anyone)[.!]?){0,2}/) != nil { return .change }
            let command = address.replacing(/^correction[.!,][ ]/, with: "")
            if command.wholeMatch(of: /(?:change|switch|set) (?:the )?<a> to [a-z-]+(?: [a-z-]+){0,4}[.!]?/) != nil ||
                command.wholeMatch(of: /(?:change to|make it|finalize|choose) [a-z-]+(?: [a-z-]+){0,4} (?:as|for) (?:the )?<a>[.!]?(?: do not act yet[.!]?)?/) != nil { return .change }
            if address.wholeMatch(of: /(?:what are|i'd like|suggest|give me|please suggest) two (?:other )?(?:options|alternatives) (?:for|to) (?:the )?(?:original )?<a>[.?]?/) != nil {
                return Self.hasPair(answer) ? .alternatives : .uncertain
            }
        } else {
            let command = address.replacing(/^(?:(?:更正|修正)(?:一下)?[，,。]|之前)/, with: "")
            if command.wholeMatch(of: /<a>[，,]?(?:先|最后|最终)?(?:按\p{Han}{1,16}办|定[为成]|改[成为用]|换[成用]|选[定择]?)\p{Han}{0,16}(?:[，,]这是我(?:正式|最终)?选的)?[。！]?(?:[，,]?(?:只做计划。)?(?:先)?(?:别|不要|什么都别)(?:执行|动手|下单|发)[。！]?)?/) != nil { return .change }
            if command.wholeMatch(of: /<a>(?:想再比较下[，,])?(?:能(?:换成|选)哪|另提|请给|推荐|给我)两(?:个|种)(?:别的|备选|可选的|方案|选项)吧?[？。]?/) != nil {
                return Self.hasPair(answer) ? .alternatives : .uncertain
            }
        }
        return .uncertain
    }

    private static func hasPair(_ answer: String) -> Bool {
        guard answer.utf8.count <= 256, RecallPolicy.direct(answer) == answer else { return false }
        let normalized = answer.lowercased()
        return normalized.wholeMatch(of: /(?:可以|建议)?(?:考虑|选)?\p{Han}{1,16}或者?\p{Han}{1,16}[。！]?/) != nil ||
            normalized.wholeMatch(of: /(?:consider |try )?[a-z-]+(?: [a-z-]+){0,3} or [a-z-]+(?: [a-z-]+){0,3}[.!]?/) != nil ||
            normalized.wholeMatch(of: /one option is [a-z-]+(?: [a-z-]+){0,3}\. another is [a-z-]+(?: [a-z-]+){0,3}[.!]?/) != nil
    }

    func reassignsOwner(_ text: String) -> Bool {
        let direct = RecallPolicy.direct(text).lowercased()
        return direct.contains(/我说的是|对象.{0,3}错|\bi (?:meant|named)\b/) ||
            direct.contains(owner) && direct.contains(/[和与、]|\b(?:and|or|both|each)\b/) &&
            direct.contains(/替代|备选|建议|选[择定]|方案|\b(?:suggest|select|alternative|option|choose)\b/)
    }

    func unresolvedDisposition(_ text: String) -> Bool {
        let line = RecallPolicy.direct(text).lowercased()
        if line.contains(owner), line.contains(property) { return true }
        if reassignsOwner(line) { return true }
        return line.contains(/^(?:只|请|我|先|再|把这项)?(?:改[为成选]|撤[销回掉]|取消|决定|前者|后者)|^(?:i |please )?(?:cancel|revoke|withdraw|undo|change|switch|choose|use|reverse) (?:only |the )?(?:it|this|that|my|last|previous|first|second|former|latter)\b/) ||
            line.contains(/(?:上一句|上句话|刚才).{0,12}(?:对象|写错|撤回|改选)|\b(?:wrong|right) (?:group|event|subject)\b/)
    }

    enum Response { case selection, comment, revision }

    /// Only a direct response to the bound event can omit both nouns.
    /// A bare ordinal cannot refer to an unobserved list or a second topic.
    static func response(_ text: String, hasOptions: Bool) -> Response? {
        if hasOptions {
            if text.wholeMatch(of: /第[一二两][个种项](?:听起来|好像|看起来)(?:有点|太|很)?[贵慢快好差]。?|the (?:first|second) (?:seems|sounds) [a-z-]+[.]?/) != nil { return .comment }
            let action = text.replacing(/^(?:(?:行|好|刚才没看清)[，,])?(?:那|不过|但)?(?:我)?(?:还是|仍然)?/, with: "")
                .replacing(/^(?:then |right, |i misread that[.,] (?:but )?|all the same, i(?:'ve| have) made up my mind[.] )/, with: "")
            if action.wholeMatch(of: /(?:定|选|改选|选择|用|要)(?:你刚才(?:说|提)的)?(?:第[一二两][个种项]|头一个|[前后]者)(?:吧|[，,]其余不动)?[。！]?/) != nil ||
                action.wholeMatch(of: /(?:i (?:choose|pick|select|am (?:sticking with|switching to))|use|let's go with) the (?:(?:first|second)(?: one)?|former|latter|one you mentioned (?:first|second))(?:, everything else stays)?[.!]?/) != nil { return .selection }
        }
        if text.wholeMatch(of: /(?:把)?这(?:项|个|次)(?:选择|决定|修改)(?:整个|全部)?(?:撤销|撤回|取消)[。！]?/) != nil ||
            text.wholeMatch(of: /(?:只)?(?:取消|撤销|撤回|撤掉)(?:刚才的|最后一次|上次的)(?:修改|变更|改动|更正)(?:[，,](?:恢复|保留|还是)(?:最初|前一次)(?:那个|定的|修改|决定))?[。！]?/) != nil ||
            text.wholeMatch(of: /再改[成为用]\p{Han}{1,16}[，,]上一次不算[。！]?/) != nil ||
            text.wholeMatch(of: /(?:cancel|undo|reverse) (?:only )?(?:that|the (?:very )?last) (?:change|amendment|revision)[.!]?(?: (?:keep|go back to) (?:the|my) (?:earlier|original) (?:choice|revision)[.!]?)?/) != nil ||
            text.wholeMatch(of: /change that to [a-z-]+(?: [a-z-]+){0,2} instead[.!]?/) != nil { return .revision }
        return nil
    }
}
