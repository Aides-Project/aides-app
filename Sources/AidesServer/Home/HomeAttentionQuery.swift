import AidesCore
import Foundation

/// Filters the device's existing Home projection. A label, an error string
/// or a waiting run cannot establish that the host recovered a reply.
enum HomeAttentionQuery: Equatable, Sendable {
    case inbox, waitingForUser, interrupted, unresolved

    func accepts(_ item: HomeAgentItem) -> Bool {
        switch self {
        case .inbox: return true
        case .waitingForUser:
            // Meeting is an approval enriched with a verified calendar link.
            return item.taskID != nil && [.waiting, .approval, .meeting].contains(item.kind)
        case .interrupted:
            return item.taskID != nil && item.kind == .waiting && item.interrupted == true
        case .unresolved: return false
        }
    }

    init?(_ language: HomeWorkspaceLanguage) {
        let text = language.text
        let tasks = text.contains("任务") || !language.words.isDisjoint(with: ["task", "tasks", "job", "jobs"])
        guard tasks || text.contains("工作区") || language.words.contains("workspace"),
              !language.priorReplyGroup, !language.inclusiveScope else { return nil }

        // An explicit task subject separates a stopped task from a stopped
        // download, device or external operation. Bare “stop” is an action.
        let interruption = #"(?:被|意外)?中断|(?:中途|半路)(?:停止|停下|停了)|停(?:止|下)?在(?:中途|半路)|\b(?:interrupted|(?:stop(?:ped)?|halt(?:ed)?)\s+(?:(?:part|half|mid)[ -]?way(?:\s+through)?|mid[- ](?:task|run)|before (?:finishing|completion)))\b"#
        let attention = #"(?:需要|待)我(?:来)?(?:处理|介入|确认)|等(?:待)?我(?:来|的)?(?:处理|确认|回复|回答|输入)?|\b(?:(?:needs?|requires?)\s+my attention|(?:waiting (?:for|on)|awaiting)\s+(?:me(?: to (?:respond|reply))?|my (?:reply|response|input)))\b"#
        let predicate: Range<String.Index>
        if tasks, let stopped = text.range(of: interruption, options: .regularExpression) {
            guard text.contains(/(?:有|几[项个]|多少|哪|吗|是否|列出|查看)|\b(?:what|which|any|did|how|show|count|list|are|is|has|have|was|were)\b/),
                  !text.contains(/^(?:please )?(?:stop|halt)\b|^(?:请|帮我)?中断(?:所有|全部|我的)?任务/) else {
                self = .unresolved
                return
            }
            predicate = stopped
            self = .interrupted
        } else if let waiting = text.range(of: attention, options: .regularExpression) {
            // Leave mixed status lists, drafting, and priority comparisons
            // to the existing scoped query parser.
            guard language.states.isEmpty, HomeWriting(question: text) == .none,
                  !text.contains(/先做|优先|先处理|\b(?:first|priority|urgent)\b/) else { return nil }
            predicate = waiting
            self = tasks ? .waitingForUser : .inbox
        } else { return nil }

        var rest = text
        rest.replaceSubrange(predicate, with: " ")
        guard !language.unsupportedFilter, Self.onlyQuestionStructure(rest) else {
            self = .unresolved
            return
        }
    }

    /// Admit complete greetings and check requests at the beginning only.
    /// Do not discard the first clause arbitrarily: it may specify a person,
    /// time or source. Leave every unconsumed qualifier for clarification.
    private static func onlyQuestionStructure(_ text: String) -> Bool {
        let greeting = #"^(?:(?:i(?:['’]m| am) (?:just )?back|我(?:刚刚?)?回来了?)[\s,.!，。！]+)?"#
        let request = #"^(?:(?:(?:can|could) you |please )?(?:just )?check(?: for me)?\b|(?:请|麻烦)?(?:帮我)?只?(?:查|看)(?:一下|下))?[\s,.!，。！]*"#
        var rest = text.replacingOccurrences(of: greeting, with: "", options: .regularExpression)
        rest = rest.replacingOccurrences(of: request, with: "", options: .regularExpression)
        let objects = #"工作区[里中]?|任务|事(?:情|项)?|\b(?:workspace|tasks?|jobs?|anything|items?)\b"#
        let question = #"请问?|有没有|是否|有|什么|哪(?:些|几|个|项)?|几[个项]|多少[个项]?|列出|查看|\b(?:what|which|how many|count|list|show(?: me)?|any|there)\b"#
        let grammar = #"目前|当前|现在|还在|还|在|了|的|吗|\b(?:please|do|does|did|have|has|been|get|got|was|were|is|are|that|of|in|my|the|this|all|still|currently|(?:right )?now)\b"#
        for pattern in [objects, question, grammar] {
            rest = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return rest.allSatisfy { $0.isWhitespace || "，。！？,.!?".contains($0) }
    }
}
