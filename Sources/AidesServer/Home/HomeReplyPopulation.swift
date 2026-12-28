import Foundation

/// The population is the argument of a coverage question, not its
/// predicate. An answer's author, a requested presentation and a separate
/// request to prove delivery must never be part of a device name.
struct HomeReplyPopulation {
    let text: String
    let count: Int?
    let invalidCount: Bool

    init(_ language: HomeWorkspaceLanguage) {
        var selector = ""
        var found: Int?
        var invalid = false
        let parts = language.text.split { "?!;。！？；,，".contains($0) }
        for (index, part) in parts.enumerated() {
            let clause = HomeWorkspaceLanguage(String(part).trimmingCharacters(in: .whitespaces))
            if index > 0, clause.onlyDescribesReplyOutput { continue }
            var value = clause.text
            // A count directly modifying the task noun is a claim to
            // check against the complete result, never a selector or rank.
            for pattern in Self.quantities {
                guard let match = value.firstMatch(of: pattern) else { continue }
                if let prefix = value[..<match.range.lowerBound].last, "每第这那".contains(prefix) { continue }
                let raw = String(match.1)
                guard let number = Self.cardinal(raw) else { continue }
                if found == nil {
                    found = number
                } else { invalid = true }
                value.replaceSubrange(match.range, with: " ")
            }
            for pattern in Self.predicates {
                value = value.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
            }
            selector += " " + value
        }
        text = selector
        count = found
        invalidCount = invalid
    }

    private static var quantities: [Regex<(Substring, Substring)>] {
        [/\b(?:all|these|those|the)\s+([0-9]+|[a-z]+(?:-[a-z]+)?)\s+(?:tasks|jobs|entries|items)\b/.matchingSemantics(.unicodeScalar),
         /([零一两二三四五六七八九十百千0-9]+)\s*[项件条个]\s*任务/]
    }

    private static func cardinal(_ raw: String) -> Int? {
        if raw == "两" { return 2 }
        if let n = Int(raw), n >= 0 { return n }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: raw.first?.isASCII == true ? "en_US" : "zh_CN")
        formatter.numberStyle = .spellOut
        guard let n = formatter.number(from: raw), n.intValue >= 0,
              formatter.string(from: n) == raw else { return nil }
        return n.intValue
    }

    // Keep any unrecognized subject words intact. The regular search
    // must still resolve an entire device name and prove all qualifiers.
    private static let predicates = [
        #"\b(?:am i |are we |i(?:['’]m| am) |we(?:['’]re| are) )?(?:still )?waiting (?:for|on) (?:you|aides|(?:the |my )?assistant) to (?:write back|respond|reply|answer)\b"#,
        #"\b(?:the )?assistant (?:has )?(?:answered|replied|responded)(?: to| on)?\b"#,
        #"\b(?:still )?(?:waiting (?:on|for)|awaiting|pending)\s+(?:the |an? )?(?:assistant['’]?s?(?: to)?)?\b"#,
        #"\b(?:(?:receive[ds]?|get|got|have|has|had|generated?|produced?|missing|without)\s+)?(?:a |an |their |no |the )?(?:assistant(?:['’]s)?\s+)?(?:repl(?:y|ies)|responses?|answers?|answered|messages?|respond)(?: by the assistant)?\b"#,
        #"\b(?:list|show|find|name|flag)\s+(?:any |the )?exceptions?\b"#,
        #"^(?:considering|regarding|among|across)\s+"#,
        #"(?:还在|正在|在)?(?:等待|等)(?:助手|你)"#,
        #"(?:助手)?(?:是不是|还没|没有|尚未|是否|已经|全都|每一项|已|有|未|都|还|生成|了|收到|得到)*(?:给我(?:们)?)?(?:助手的?)?(?:回复|答复|回应|回答|作答|消息)(?:过|了|吗|吧|么)*"#,
        #"(?:列出|找出|有)?例外"#,
        #"(?:这|那)(?:一|整)?(?:组|批|些)"#
    ]
}

extension HomeWorkspaceLanguage {
    /// An initiation verb may describe how the whole list was
    /// created. Only a device argument narrows it to one origin.
    /// Preserve explicit labels, including any unfamiliar qualifiers.
    static func normalizingInitiator(in line: String) -> String {
        var value = line
        let anyDevice = #"\b(?:(?:from|on|across|by|using)\s+)?(?:all|both|any|each|every|different|multiple|various)(?: of)?(?: the| my| our| paired| available| connected)* devices?\b|(?:来自|从|由|在)?(?:所有|全部|各|不同|多)(?:台|个)?(?:已配对的?|配对的?)?设备(?:上)?"#
        let owner = #"\b(?:i|we)(?: have| had|['’]ve)? (?:initiated|launched|started|created|submitted|sent|requested)(?!\s+(?:on|from|using|by|via)\b)|(?:我|我们)(?:之前|刚才|曾经|已经)?(?:发起|提交|创建|发出)(?:过|了)?的?(?=(?:全部|所有|哪些|任务|事项|什么|每|这|那|\s|$))"#
        value = value.replacingOccurrences(of: anyDevice, with: " all devices ", options: .regularExpression)
        value = value.replacingOccurrences(of: owner, with: " ", options: .regularExpression)
        // A passive verb without an origin argument is not a name.
        value = value.replacingOccurrences(
            of: #"\b(?:submitted|initiated|created|launched|requested)(?=\s*(?:(?:in|within) (?:this|the|my|our) workspace)?$)"#,
            with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"(?:在)?(?:这个|当前|本)(?:工作区)(?:里|中)?"#,
            with: "工作区", options: .regularExpression)
        return value
    }

    var replyPopulation: HomeReplyPopulation { HomeReplyPopulation(self) }

    /// A second clause about what to show or what counts as proof
    /// carries no new subject. Reject any unparsed restriction instead
    /// of silently applying the previous device or ignoring a name.
    fileprivate var onlyDescribesReplyOutput: Bool {
        guard !workspace, !negatesStatus else { return false }
        if exceptionsOnly { return true }
        let tokens = Self.scopeTokens.union(HomeOverviewQuery.grammar).union([
            "delivery", "delivered", "prove", "proof", "verify", "we", "external", "action", "actions", "really",
            "actually", "mean", "means", "alone", "went", "through", "requests", "request", "ran",
            "that", "whether", "exception", "exceptions", "them", "if", "missing", "anything",
            "gaps", "ones", "some", "outstanding", "us", "only", "about", "give", "as", "well"])
        let predicate = text.range(of: #"\b(?:delivery|delivered|executed|prove|proof|external|mean|missing|exceptions?|gaps|outstanding)\b|(?:实际|执行|送达|办完|办结|漏|缺|例外|证明)"#, options: .regularExpression)
        guard predicate != nil else { return false }
        let rest = text.replacingOccurrences(
            of: #"(?:操作|能否|是否|如果|有没|有没有|已经|说明|证明|意味|代表|表示|确实|实际|执行|送达|办完|办结|外部|成功|遗漏|缺少|例外|没有|需要|只|给出|列出来|告诉我|有|缺|的|也|能|都|了|吗|就|这|话|请|几|哪|个|列|出|说)"#,
            with: " ", options: .regularExpression)
        return rest.split { !$0.isLetter && !$0.isNumber }.allSatisfy { tokens.contains(String($0)) }
    }
}
