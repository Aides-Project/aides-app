import AidesCore
import Foundation

/// Parse the question after extracting a quoted label. Scope, predicates
/// and navigation are separate from the words that may identify a source.
/// Unknown qualifiers must not become permission to discover more tasks.
struct HomeWorkspaceLanguage {
    let text: String
    let words: Set<String>

    init(_ text: String) {
        self.text = text
        self.words = Set(text.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    /// Extract at most one entire quoted label. A contraction in the
    /// question must not consume the opening quote of a one-letter title.
    static func subject(_ input: String) -> (body: String, label: String?, ambiguous: Bool) {
        let closing: [Character: Character] = ["“": "”", "‘": "’", "\"": "\"", "「": "」", "《": "》", "'": "'"]
        var body = ""
        var start: String.Index?
        var end: Character?
        var label: String?
        for index in input.indices {
            let character = input[index]
            if character == "'" || character == "’" {
                let before = input[..<index].last
                let after = input[input.index(after: index)...].first
                let pluralPossessive = start == nil && before?.lowercased() == "s" && after?.isWhitespace == true
                if pluralPossessive || (before?.isLetter == true && after?.isLetter == true && before?.isASCII == true && after?.isASCII == true) {
                    if start == nil { body.append(character) }
                    continue
                }
            }
            if let opening = start {
                guard character == end else { continue }
                let name = input[opening..<index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard label == nil, !name.isEmpty else { return (input, nil, true) }
                label = name
                start = nil
                body.append(" ")
            } else if let close = closing[character] {
                start = input.index(after: index)
                end = close
            } else {
                body.append(character)
            }
        }
        // A concrete noun phrase can designate the title without
        // quotation marks. Bind only a delimited phrase, not leftover
        // constraints from an inventory question. The regular authorized
        // search still has to verify the complete title.
        if start == nil, label == nil {
            let text = body.lowercased()
            if let phrase = text.firstMatch(of: /\bthe\s+((?!the\b)[\p{L}\p{N}-]+(?:\s+(?!the\b)[\p{L}\p{N}-]+){0,5}?)\s+(?:task|job)\b/),
               text[phrase.range.upperBound...].contains(/^\s*(?:$|[,.?!;]|(?:for|from|on|to|with|itself|assigned|targeted|submitted|is|has|was|still)\b)/),
               !text.contains(/\b(?:means?|translate|define|explain the (?:term|word))\b/) {
                let noun = String(phrase.1)
                let language = Self(noun)
                // Nested determiners can attach to different nouns. Leave
                // those requests to the ordinary term search rather than
                // treating the entire outer phrase as a nonexistent title.
                if !language.words.contains("the"), !language.workspace, language.states.isEmpty, !language.replyPredicate, !language.refersToList,
                   !language.negatesStatus, !language.unsupportedFilter,
                   language.words.isDisjoint(with: ["another", "next", "previous", "current", "latter", "former", "other", "same", "assigned", "original"]),
                   !HomeListIntent.containsOnlyPredicates(noun),
                   HomeOverviewQuery.ordinals(in: noun, comparing: false)?.isEmpty == true {
                    return (text.replacingCharacters(in: phrase.1.startIndex..<phrase.1.endIndex, with: " "), noun, false)
                }
            }
        }
        return (body, label, start != nil)
    }

    private func mentions(_ phrases: String...) -> Bool {
        phrases.contains { text.contains($0) }
    }

    var workspace: Bool {
        !words.isDisjoint(with: ["task", "tasks", "job", "jobs", "workspace", "approvals", "inbox", "queue", "backlog"]) ||
            mentions("工作区", "任务", "审批", "待办", "待我", "事项", "队列", "排队", "工作进度", "工作清单")
    }

    private static let listReferences = [
        "these tasks", "those tasks", "of those", "of these", "of them", "this list", "that list", "the list above",
        "these items", "those items", "above tasks", "above items", "these results", "those results",
        "这个清单", "整个清单", "原清单", "刚才那份", "这批", "这些", "那些", "刚才的清单", "上一份", "那一批", "这一组", "它们", "前面那些", "这份清单", "这个列表", "上述", "上面的", "刚列出", "刚才列"
    ].sorted { $0.count > $1.count }

    var refersToList: Bool { Self.listReferences.contains { text.contains($0) } }

    var withoutListReferences: String {
        Self.listReferences.reduce(text) { $0.replacingOccurrences(of: $1, with: " ") }
    }

    /// An inventory of finished outputs has a positive, independently
    /// verifiable predicate. "Do the tasks all have replies?" instead
    /// needs the original population, including tasks with no reply.
    /// Keep qualifiers intact for normal device, name and scope checks.
    var outputInventory: String? {
        guard mentions("回复", "答复", "回应", "repl", "response", "answer"),
              !priorReplyGroup, !refersToObject, !unsupportedFilter,
              !mentions("任务", "待办", "例外", "还没", "未", "不", "没有", "缺", "之前", "刚才", "上次", "改写", "翻译", "原文"),
              words.isDisjoint(with: ["tasks", "task", "job", "jobs", "not", "t", "never", "no", "missing",
                  "exceptions", "previous", "above", "those", "these", "them", "first", "last", "external"]),
              HomeWriting(question: text) == .none else { return nil }

        if mentions("回复", "答复", "回应") {
            // Quantifying a noun ("所有已生成的回复") selects records.
            // A universal predicate ("是否都已生成回复") checks coverage.
            guard !mentions("都", "是否", "是不是", "吗", "了没", "整组", "一组", "如果", "哪些没"),
                  mentions("列", "显示", "查看", "所有", "全部", "每条", "有哪些", "多少", "几条") else { return nil }
            let pattern = #"(?:已经|已)?(?:生成|完成|结束)(?:了)?的?(?:回复|答复|回应)"#
            guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return text.replacingOccurrences(of: pattern, with: "已完成任务", options: .regularExpression)
                .replacingOccurrences(of: "多少条", with: "多少项")
                .replacingOccurrences(of: "几条", with: "几项")
                .replacingOccurrences(of: "这里", with: "")
        }
        let inventory = !words.isDisjoint(with: ["list", "show", "which", "what", "many", "count", "display"])
        guard !words.isDisjoint(with: ["reply", "replies", "response", "responses", "answer", "answers"]),
              inventory || (!words.isDisjoint(with: ["every", "all", "each"]) &&
                  words.isDisjoint(with: ["are", "is", "were", "was", "do", "did", "does", "have", "has"])) else { return nil }
        let noun = #"(?:repl(?:y|ies)|responses?|answers?)"#
        let status = #"(?:completed?|finished|ready|generated|done)"#
        let pattern = #"\b(?:"# + status + #"\s+"# + noun + "|" + noun +
            #"\s+(?:(?:which|that|are|were|have|has|been|already|now)\s+)*"# + status + #")\b"#
        guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return text.replacingOccurrences(of: pattern, with: "completed tasks", options: .regularExpression)
    }

    var priorReplyGroup: Bool {
        refersToList || mentions("这组", "那组", "整组", "其中", "这份", "刚才列", "前面列", "这一批",
                                 "列表里", "清单里", "那一组", "这一批", "前面列", "这份", "每一条", "每一项",
                                 "in the list", "on the list", "of the list", "the group", "the set", "the whole set", "the entire group", "previous list",
                                 "this group", "that group", "those entries", "this set", "that set", "the entire list")
    }

    /// "Only the exceptions" can continue a verified coverage check.
    /// Arbitrary exceptions (e.g. a programming question) cannot do so.
    var exceptionsOnly: Bool {
        guard mentions("例外", "还没有的", "缺少的", "exception", "missing ones", "without one") else { return false }
        let rest = text.replacingOccurrences(
            of: #"(?:例外项?|还没有的|缺少的|其中|哪几?[个项条]|请|只|要|需|给我|列出|列|看|把|来|那些|这次|的|就好|即可|[，。！？、])"#,
            with: "", options: .regularExpression)
        let allowed: Set<String> = ["please", "just", "the", "exceptions", "exception", "which", "ones", "are",
                                    "any", "show", "me", "only", "list", "missing", "those", "without", "one",
                                    "give", "tell", "us", "display", "filter", "out", "them", "of", "if", "there", "were"]
        return rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).allSatisfy { allowed.contains(String($0)) }
    }

    /// A bare exception request may omit the subject. If a new subject
    /// appears (for example, exceptions in a program), do not import the
    /// workspace list. This grammar applies only after a coverage check.
    var omittedReplySubject: Bool {
        let residual = text.replacingOccurrences(
            of: #"(?:请|只|需|给我|列出|列|说|看|要|的|把|例外|还没|没有|缺|遗漏|漏回|收到|有|没|那些|哪些|情况|单独|其他|其余|不必|不用|重复|已经|就行|即可|单)"#,
            with: " ", options: .regularExpression)
        let grammar = Self.scopeTokens.union(HomeOverviewQuery.grammar).union([
            "there", "them", "filter", "where", "down", "which", "us", "that", "exceptions", "exception",
            "outliers", "gaps", "lacking", "missing", "nothing", "back", "might", "be", "hasn", "haven", "if"])
        return residual.split { !$0.isLetter && !$0.isNumber }.allSatisfy { grammar.contains(String($0)) }
    }

    var attentionQuery: HomeAttentionQuery? { HomeAttentionQuery(self) }

    enum AwaitedActor { case user, assistant, other }

    /// Identify the person being waited on. A first-person subject and
    /// a first-person object have opposite roles. A possessive alone
    /// ("my …") cannot distinguish the user from a third party.
    var awaitedActor: AwaitedActor? {
        guard mentions("wait", "等", "need") else { return nil }
        if text.contains(/\b(?:waiting (?:for|on)|awaiting)\s+(?:(?:an?|the|my|our) )?(?:assistant|aides|you)(?:['’]s)?\b|等(?:待)?(?:(?:我的?|你的?)?(?:助手|aides)|你的?(?:回复|答复|回答))/) {
            return .assistant
        }
        // 的 can attach the relative clause to its task noun. It does
        // not make an arbitrary possessive (my colleague) the user.
        if text.contains(/等(?:待)?我的(?:任务|事项|审批|待办)/) { return .user }
        if text.contains(/\b(?:waiting (?:for|on)|awaiting|needs?)\s+(?:me|the user|(?:my|your) (?:input|approval|response|reply|answer|decision))\b|等(?:待)?(?:用户|我(?:的)?(?:回复|答复|回答|审批|确认|处理|输入|操作|决定|来|一下|[，？。 ]|$))/) {
            return .user
        }
        if text.contains(/\b(?:waiting (?:for|on)|awaiting)\s+(?:(?:an?|the|any) )?(?:response|repl(?:y|ies)|answer)s?\b/) {
            if text.contains(/\b(?:reply|response|answer)\s+from\s+(?!(?:(?:the|an?) )?(?:assistant|aides|you)\b)/) { return .other }
            return .assistant
        }
        if text.contains(/等(?:待)?(?:到)?(?:了)?(?:回复|答复|回答)|\bwaiting to hear back\b/) { return .assistant }
        if text.contains(/\b(?:waiting (?:for|on)|awaiting)\s+(?!approval\b|input\b)|等(?:待)?(?:我|他|她|[^\s，。？!]{1,12}(?:回复|答复|回答))/) {
            return .other
        }
        return nil
    }

    var waitingForUser: Bool { awaitedActor == .user }

    /// The actor matters: a task waiting for a person is an inbox item.
    /// Waiting for the assistant calls for a check of reply records.
    var replyPredicate: Bool {
        // An independent request for a definition or an answer to a
        // new question does not ask about the generation of task replies.
        if !workspace && !priorReplyGroup && !mentions("助手", "assistant") &&
            (mentions("answer to ", "answers to ", "response to ", "responses to ") ||
             (text.range(of: #"^what (?:is|are)\b.+\b(?:answer|response|reply)\s+\p{L}+"#, options: .regularExpression) != nil &&
              words.isDisjoint(with: ["them", "they", "those", "these", "ones", "received", "missing", "without", "awaiting"]))) {
            return false
        }
        if awaitedActor == .assistant { return true }
        if mentions("回复", "答复", "回应", "回答", "作答", "回音") ||
            !words.isDisjoint(with: ["replied", "reply", "replies", "response", "responses", "answered",
                                     "answer", "answers", "respond", "responded", "unanswered"]) { return true }
        guard words.contains("assistant") || mentions("助手") else { return false }
        return mentions("消息", "回信", "回了", "等", "message", "written back", "wrote back", "await", "waiting")
    }

    var waitingForReply: Bool {
        guard !waitingForUser, replyPredicate else { return false }
        if awaitedActor == .assistant { return true }
        // A sentence-final yes/no alternative does not assert a missing
        // reply. Keep a negation in front of the predicate intact.
        let predicate = text.replacing(/了没(?:有)?$/, with: "")
        return predicate.contains(/没/) || mentions("等", "未", "缺", "await", "waiting", "pending", "missing", "without") ||
            !words.isDisjoint(with: ["unanswered", "no"])
    }

    var checksReplies: Bool {
        if exceptionsOnly { return true }
        guard !waitingForUser, replyPredicate else { return false }
        // A plural definite subject in a yes/no question asks whether
        // the group has replies, even without an explicit quantifier.
        if workspace && text.contains(/^(?:have|did|were|are|do)\s+(?:the|my|our|your)\s+(?:tasks|jobs|entries|items)\b/) {
            return true
        }
        return priorReplyGroup || waitingForReply || !words.isDisjoint(with: ["these", "those", "they"]) ||
            (words.contains("assistant") && !words.isDisjoint(with: ["which", "who", "entries", "items", "ones"])) ||
            !words.isDisjoint(with: ["all", "every", "each", "exceptions", "missing", "without", "unanswered"]) ||
            mentions("每个", "全部", "都", "一组", "例外", "还没", "哪些没", "未生成", "哪些未",
                     "which ones", "no reply", "no response", "no replies", "how many", "多少", "几项")
    }

    var asksAboutRetry: Bool {
        mentions("重试", "重新运行", "再试", "重跑", "retry", "try again", "rerun") &&
            mentions("可以", "能否", "适合", "安全吗", "应该", "要不要", "不要执行", "不用执行", "别执行",
                     "should", "could", "can i", "would", "safe", "do not", "don't", "worth")
    }

    var refersToObject: Bool {
        mentions("这一项", "上一项", "这一条", "刚才那", "刚才的任务", "上个任务", "这个任务", "那项任务",
                 "this task", "that task", "that item", "that entry", "this one", "the previous task")
    }

    var wantsComparison: Bool {
        mentions("these two", "those two", "both of", "those items", "相比较", "相比", "两项", "这两个", "那两个")
    }

    var refresh: Bool {
        mentions("重新列", "重列", "刷新", "从头列", "重新查", "refresh", "relist", "start over", "list again") &&
            mentions("清单", "列表", "上次", "刚才", "原来", "之前", "previous", "same", "this list", "the list")
    }

    /// A count with no named object can only refer to a verified
    /// selection. Independent arithmetic or a new noun fails this
    /// closed grammar and cannot borrow the last page.
    var countOfSelection: Bool {
        guard words.contains("many") || words.contains("count") || words.contains("total"),
              !words.isDisjoint(with: ["list", "set", "group", "there", "overall", "altogether", "total", "them"]) else {
            return false
        }
        let grammar: Set<String> = ["how", "many", "what", "s", "is", "are", "were", "there", "in", "on", "of", "the",
            "whole", "entire", "original", "previous", "earlier", "current", "that", "this", "above", "list", "set", "group",
            "all", "them", "overall", "altogether", "total", "count", "please", "items", "entries", "across", "pages"]
        return words.isSubset(of: grammar)
    }

    var asksForTotal: Bool {
        if countOfSelection { return true }
        guard !workspace && !mentions("of the ", "minutes", "hours") else { return false }
        return mentions("总共", "总数", "一共有", "一共几", "共多少", "合计", "加起来", "the total", "in total", "altogether") &&
            (refersToList || mentions("多少", "几项", "几条", "几个", "总数", "the total", "how many"))
    }

    var continuation: Bool {
        // Navigation can contain politeness and a list noun but no new
        // subject filter. Never apply a fresh filter to yesterday's cursor.
        if mentions("列完", "列全", "列齐", "到最后一页", "还有遗漏", "还有漏掉",
                    "is that all", "show all of them", "reached the end", "any left", "anything left") &&
            !workspace && states.isEmpty { return true }
        guard mentions("下一页", "下页", "下批", "下一批", "再列", "往下", "继续", "接着", "其余", "剩下", "剩余", "余下",
                        "还有", "其他", "别的", "更多", "补全", "列完", "延续", "next", "more", "else", "others", "rest", "continue", "remaining", "keep going", "after those", "一批") else { return false }
        return Self.stripped(text, removing: Self.pageWords).isEmpty
    }

    var allDevices: Bool {
        mentions("所有设备", "全部设备", "各台设备", "各设备", "跨设备", "不同设备", "all devices", "every device", "both devices")
    }

    static let exclusions = [
        "排除", "不包括", "不包含", "不含", "除去", "不算", "除了", "不想看", "不要列", "别列", "不要看", "别看", "不显示",
        "except ", "excluding ", "exclude ", "other than", "without ", "omit ", "not including", "去掉", "移除"
    ]

    var unsupportedFilter: Bool {
        Self.exclusions.contains { text.contains($0) }
    }

    /// “All tasks including failures” has no restrictive status predicate.
    /// “Completed and failed” has two. A queue waiting to run does not
    /// imply it is waiting for the user.
    var inclusiveScope: Bool {
        guard workspace else { return false }
        if mentions("all statuses", "all states", "regardless of", "irrespective of", "not just", "not only", "whether ",
                    "不论状态", "无论", "不管状态", "不限状态", "所有状态", "各种状态", "不只是", "不只看") { return true }
        if mentions("也算", "也要列", "也要包括", "也要包含", "也包括", "也包含", "也列") {
            let clauses = text.split(whereSeparator: { ",，。;；?？!！".contains($0) })
            if let first = clauses.first, clauses.count > 1, HomeWorkspaceLanguage(String(first)).states.isEmpty {
                return true
            }
        }
        let markers = ["including", "include ", "even the", "even if", "as well as", "包括", "包含", "哪怕", "即使"]
        guard let split = markers.compactMap({ text.range(of: $0)?.lowerBound }).min() else { return false }
        let prefix = HomeWorkspaceLanguage(String(text[..<split]))
        let explicitAll = mentions("全部", "所有", "整个", "全量", "每个", "all ", "every ")
        return (prefix.workspace || explicitAll) && prefix.states.isEmpty
    }

    /// The selector currently supports positive states and inclusive
    /// inventories. It cannot implement a complement as a positive filter.
    var negatesStatus: Bool {
        guard !states.isEmpty, !inclusiveScope else { return false }
        let english = #"\b(?:not|never|no longer|[a-z]+n['’]t|non[- ])(?:\s+(?:yet|been|currently|already|still|in|the|as|marked))*[\s-]*(?:run(?:ning)?|in progress|underway|active|queue[d]?|done|completed?|finished|failed|scheduled|cancell?ed)\b"#
        let chinese = #"(?:不|没|未|并非|排除)(?:是|有|在|处于|正在|已经|已|了|进入|被|的|\s)*(?:排队|队列|运行|执行中|进行中|完成|做完|结束|失败|取消|安排)"#
        return text.range(of: english, options: .regularExpression) != nil ||
            text.range(of: chinese, options: .regularExpression) != nil
    }

    var states: Set<WorkStatus> {
        var values = Set<WorkStatus>()
        if mentions("queue", "backlog", "排队", "队列", "等待运行", "等待执行", "等待开始", "待执行", "尚未开始", "waiting to run") {
            values.insert(.queued)
        }
        let running = text.replacingOccurrences(of: "等待运行", with: "")
        if ["running", "in progress", "underway", "active tasks", "运行", "进行中", "在跑", "正在执行"].contains(where: running.contains) {
            values.insert(.running)
        }
        if mentions("finished", "completed", "done", "wrapped up", "完成", "结束", "做完") { values.insert(.completed) }
        if mentions("scheduled", "已安排", "已计划") { values.insert(.scheduled) }
        if mentions("failed", "failure", "失败", "出错") { values.insert(.failed) }
        if mentions("canceled", "cancelled", "取消了", "已取消", "取消的") { values.insert(.cancelled) }
        if !values.isEmpty && mentions("waiting for me", "waiting for my", "pending approval", "待办", "审批", "等我", "等待我") {
            values.insert(.waiting)
        }
        return values
    }

    /// Do not strip words from an explicitly named task. These are
    /// function words only in the unquoted part of a workspace query.
    static let scopeWords = [
        "完整", "想看", "无论", "不管", "不限", "不只看", "不只是", "分页", "按页", "各自", "每项", "逐条", "一览", "分批",
        "整个工作区", "这个工作区", "当前工作区", "工作区中", "工作区里", "工作区", "所有设备", "全部设备", "各台设备",
        "各设备", "不同设备", "跨设备", "请问", "替我", "麻烦", "帮忙", "烦请", "可否", "能不能", "能否", "可以", "一下", "谢谢",
        "给我", "为我", "重新", "从头", "刷新", "重列", "我要看", "我想看", "我想知道", "看下", "查一下", "查看", "查询", "展示", "显示", "列出来", "列出",
        "列一下", "罗列", "列举", "清单", "列表", "梳理", "概览", "综合", "总览", "统计", "总结", "汇总", "报告", "一份",
        "包括在内", "也要包括", "也要包含", "包括", "包含", "也算", "在内", "一并", "也要", "每个", "所有", "全部", "全量",
        "不论状态", "各种状态", "按状态", "进行中的", "仍然", "仍在", "仍", "至今", "到现在", "到目前为止", "已经",
        "队列中", "队列里", "等待运行", "等待执行", "等待开始", "待执行", "尚未开始", "发出的", "创建", "提交", "下发",
        "一项项", "逐项", "逐个", "依次", "核对", "从头到尾", "过一遍", "全部状态", "所有状态",
        "只列", "只看", "只要", "指定", "我想", "算上", "取消的", "再给", "列", "每一项", "所有任务", "只", "给", "个", "想",
        "正在排队", "已排入", "我", "把", "将", "并", "及", "与", "或者", "或", "也", "中", "里", "下", "全", "吧", "能", "吗"
    ]
    static let scopeTokens = Set("""
        refresh again relist d like want please could would may you kindly thanks thank give get fetch find provide return see display list out across
        starting start with pages our those statuses just not irrespective them matter no its included otherwise finish t limit don
        name altogether ended came even only entire whole whatever every everything each both all jobs job workspace their full complete overview report
        including include includes even ones regardless whether well as that have had current far until since
        also in too yet queue backlog started waiting run for still status all states pending state created
        submit send sent originating origin originate originated issued assigned submitted named sent launched summarize summary
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let pageWords = ([
        "后面", "往后", "接上", "接下去", "接着来", "没列完", "下去", "下一个", "后面的", "继续列", "上回", "接续", "上一个", "过的", "有没有", "没有", "是否", "了", "都", "接下来", "最后", "一批", "再看", "刚才", "上次", "前面", "清单", "先前", "刚刚", "延续", "未列", "这页", "补全", "完", "完了", "完毕", "请给", "看看", "后续", "下面", "没", "翻", "下一页", "下页", "下一批", "下批", "剩下", "剩余", "余下", "其余", "其他", "别的", "继续", "接着", "往下", "还有",
        "更多", "哪些", "什么", "任务", "结果", "事项", "一页", "再", "列", "请", "的", "吗", "呢", "看", "有", "项"
    ] + scopeWords).sorted { $0.count > $1.count }
    private static let pageTokens = Set("""
        from there did i those after that this list of next above prior previous finish showing listing go carry further remaining more else page batch another any anything others rest continue remaining left results items tasks what which
        keep going show please the and are there me a of in can do we us is it on
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func stripped(_ line: String, removing phrases: [String]) -> [String] {
        var remainder = line
        if line.contains(where: { !$0.isASCII }) {
            for phrase in phrases {
                remainder = remainder.replacingOccurrences(of: phrase, with: " ")
            }
        }
        return remainder.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter {
            !pageTokens.contains($0) && !scopeTokens.contains($0)
        }
    }
}
