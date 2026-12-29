import AidesCore
import Foundation

/// Queries operate on typed facts. No question, prior answer or matched
/// string can make a source eligible or change a task.
struct HomeOverviewQuery {
    enum Focus: Equatable, Sendable {
        case general, review, progress, detail, choose, change, more
    }
    enum Relation: Equatable, Sendable { case any, crossArea, advancedEvent }
    enum DeviceRole: String, Codable, Equatable, Sendable { case origin, target, execution }
    enum Participant: Sendable { case caller, host, named(String) }

    var focus: Focus
    var statuses = Set<WorkStatus>()
    var terms: [String] = []
    var positions: [Int] = []
    var compare = false
    var requiresList = false
    var replyCheck = false
    var expectedPopulation: Int?
    var retryAdvice = false
    var absolutePosition: Int?
    var positionPage: Int?
    var lastOnPage = false
    var currentPage = false
    var distribution = false
    var refresh = false
    var countOnly = false
    var wantsPriority = false
    var implicitDraft = false
    var recent = false
    var exact = false
    var attentionQuery: HomeAttentionQuery?
    var relation: Relation?
    var deviceRole: DeviceRole?
    var participant: Participant?
    var conflictingDeviceRoles = false
    var assignedTarget: UUID?
    var intersectingTarget: UUID?
    var exclusion: HomeExclusion?

    init(_ question: String, initial: Bool = false, parsed: HomeListIntent? = nil) {
        let intent = parsed ?? HomeListIntent(question)
        let subject = intent.subject
        if intent.invalidAssignment {
            conflictingDeviceRoles = true
            focus = .choose
            return
        }
        if intent.originClause.blocked { focus = .choose; return }
        if let name = subject.label {
            terms = [name]
            exact = true
        }
        if initial, intent.assignedTarget == nil, intent.originClause.name == nil, !exact, !subject.ambiguous, let base = intent.language.initialInventory {
            let selection = Self(base)
            if selection.focus == .progress && selection.statuses == intent.language.states && selection.terms.isEmpty {
                self = selection
                return
            }
        }
        let text = intent.language.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        func has(_ phrases: String...) -> Bool { phrases.contains { text.contains($0) } }
        let language = text == intent.language.text ? intent.language : HomeWorkspaceLanguage(text)
        let writing = HomeWriting(question: text) == .compose
        let actor = language.awaitedActor
        if !exact, actor == .other, language.workspace || language.refersToList || language.replyPredicate {
            focus = .choose
            return
        }
        let draftFollowUp = has("about it", "about them", "for this one", "针对这", "关于这") ||
            (writing && has("these", "those", "them", "the list", "above", "这些", "这几", "它们", "上述", "以上", "这份列表"))
        let workspaceDraft = writing && has("task", "job", "workspace", "approval", "pending decision", "工作区", "任务", "待办", "审批")
        countOnly = language.words.contains("count") || has("how many", "total number", "count ", "多少", "几个", "几项", "总数", "数量")
        wantsPriority = has("which first", "comes first", "do first", "go first", "handle first", "first priority", "priority", "urgent", "earliest", "prioriti", "先做", "先看", "先处理", "优先", "最急", "紧急", "最早")
        implicitDraft = writing && has("summary", "response", "reply", "report", "update", "回复", "报告", "汇总", "摘要", "总结")
        let draftSelection = writing && (exact || intent.singleReference || has("第", " item", " one", "这一项", "那项"))
        if workspaceDraft && intent.wholeWorkspace && !exact && has("result", "outcome", "结果", "成果") {
            // A task-state inventory contains no deliverable content.
            // Even a single complete page cannot substantiate a full
            // report of each underlying result.
            focus = .choose
            return
        }
        if !draftSelection && !draftFollowUp && !workspaceDraft && !language.refersToList && ["write ", "translate ", "draft ", "rewrite ", "compose ", "写一", "翻译", "帮我写", "起草", "改写"]
            .contains(where: { text.hasPrefix($0) }) {
            focus = .general
            return
        }
        // A verified assignment has already been separated from the origin.
        // Reject unbound additional roles. Assignment cannot prove execution.
        let allSources = language.allDevices || has("from this workspace", "from the workspace", "from my workspace", "从这个工作区")
        let origin = intent.originClause.name != nil || !allSources && (has("from ") || intent.originVerb || intent.sourceArgument != nil)
        let target = text.contains(HomeOriginClause.targetPrefix) || has("目标设备", "指定设备", "send to ") ||
            (has("指定") && has("执行", "运行"))
        let execution = has("executed by", "running on ", "run on ", "executed on ", "上执行", "上运行", "负责执行")
        assignedTarget = intent.assignedTarget
        if origin && (target || execution) {
            conflictingDeviceRoles = true
            focus = .choose
            return
        }
        retryAdvice = language.asksAboutRetry
        replyCheck = language.checksReplies && !writing && !exact
        // “Don't send it” limits a draft. A positive request to send
        // remains an action and is never interpreted as permission.
        let excludesAction = text.contains(/\b(?:do not|don['’]t|never|without)\s+(?:actually\s+)?(?:send|approve|cancel|execute|retry|pause|change)|(?:不要|别|无需|不用|禁止|不必)(?:帮我|替我|实际|自动)?(?:批准|执行|同意|重试|取消|发送|暂停)/)
        let sendRequest = text.replacing(/\b(?:do not|don['’]t|never)\s+send it\b/, with: "").contains("send it")
        if !retryAdvice && !excludesAction && (["ok", "okay", "yes", "sure", "go ahead", "do it", "approve", "approve it",
            "好", "可以", "好的", "同意", "确认", "通过", "执行", "批准", "就这样", "继续吧"].contains(text)
            || has("帮我批准", "替我批准", "替我执行", "替我重试", "帮我执行", "全部批准", "approve all", "cancel the task") || sendRequest
            || ["approve ", "please approve ", "cancel ", "retry ", "pause ", "批准", "确认执行", "暂停", "重试"]
                .contains(where: { text.hasPrefix($0) })) {
            focus = .change
            return
        }
        if replyCheck ? intent.replyClause.negatesStatus : language.negatesStatus {
            focus = .choose
            return
        }
        if subject.ambiguous {
            // A single exact-name filter cannot prove a multi-name request.
            focus = .choose
            return
        }
        if language.unsupportedFilter && language.workspace && !replyCheck {
            focus = .choose
            return
        }
        if !exact, !writing, !replyCheck, !retryAdvice {
            if intent.workspaceOverview { focus = .progress; return }
            if intent.currentObjectProgress { focus = .detail; requiresList = true; return }
        }
        if !exact && language.refresh && !language.workspace {
            refresh = true
            focus = .more
            return
        }
        if intent.groupsByOrigin {
            countOnly = true
            distribution = true
            requiresList = true
            if language.refersToList || !language.workspace {
                // An extra predicate needs its own search. Never report the
                // original total as a count of the requested subset.
                focus = language.states.isEmpty ? .detail : .choose
            } else {
                statuses = language.inclusiveScope ? [] : language.states
                focus = .progress
            }
            return
        }
        if !exact && intent.pageOnly && language.continuation {
            focus = .more
            return
        }
        if !exact && (intent.pageOnly || intent.lastOnPage) {
            lastOnPage = intent.lastOnPage
            currentPage = true
            requiresList = true
            compare = has("比较", "对比", "compare", "difference")
            let page = intent.lastOnPage && !intent.pageOnly ? Self.pageSelection(text) : (text, nil)
            guard let (body, number) = page, let raw = Self.ordinals(in: body, comparing: compare),
                  raw.allSatisfy({ $0 <= HomeOverviewPage.limit }) else { focus = .choose; return }
            positions = raw.map { $0 - 1 }
            positionPage = number
            focus = .detail
            return
        }
        if !exact, !writing, !replyCheck, let predicate = language.attentionQuery {
            attentionQuery = predicate
            focus = predicate == .unresolved ? .choose : .review
            return
        }
        if !exact && !intent.devicePopulation && (language.asksForTotal || (countOnly && language.refersToList)) {
            countOnly = true
            requiresList = true
            focus = .detail
            return
        }
        if !exact && (language.continuation || intent.continuesListing) {
            focus = .more
            return
        }
        if ["how many", "how many are there", "how many in total", "how many of them",
            "多少", "多少项", "有几项", "一共多少", "一共有多少", "总共几项", "总共多少项"].contains(text) {
            focus = .detail
            return
        }
        // An ordinal on a conversation turn is not an index into a task
        // list. Likewise a standalone quantity question needs no workspace
        // evidence unless the subject identifies a workspace source.
        if !exact && has("first question", "first message", "first answer", "first reply", "first section",
                         "第一个问题", "第一条消息", "第一条回答", "第一条回复", "第一段", "第一轮") &&
            !has("task", "approval", "pending decision", "任务", "待办", "审批") {
            focus = .general
            return
        }
        let crossArea = has("跨领域", "跨区域", "不同领域", "多个领域", "跨域", "cross-area", "cross area",
                            "across areas", "multiple areas", "different areas")
        if has("提前了多久", "提前多久", "提前了多少", "提前多少", "how much earlier", "how far forward",
               "how much sooner", "how much did the event move") {
            countOnly = false
            relation = .advancedEvent
        } else if has("依赖", "关联", "联动", "相互影响", "dependencies", "dependency", "depend on",
                      "linked tasks", "are linked", "are related", "connections between", "relationships") {
            relation = crossArea ? .crossArea : .any
        }
        if relation != nil {
            focus = .review
            return
        }
        let here = intent.localDevice
        let host = has("主机", "workspace host", "the host")
        if assignedTarget != nil { deviceRole = intent.originClause.name == nil ? .target : .origin }
        else if allSources { deviceRole = nil }
        else if origin { deviceRole = .origin }
        else if target { deviceRole = .target }
        else if host || execution { deviceRole = .execution }
        else if here { deviceRole = .origin }
        if here && host { focus = .choose; return }
        if deviceRole != nil {
            if assignedTarget != nil, let name = intent.originClause.name { participant = .named(name) }
            else if here { participant = .caller }
            else if host { participant = .host }
            else if deviceRole == .origin, let argument = intent.sourceArgument, exact {
                participant = .named(argument)
            }
        }
        compare = language.wantsComparison || has("compare", "these two", "both of", "between them", "difference", "which of them",
                      "比较", "两项", "这两个", "它们", "区别", "这几项", "这些", "哪项更")
        requiresList = compare || language.refersToList || draftFollowUp || countOnly || replyCheck || retryAdvice || intent.singleReference
        guard let (selection, pageNumber) = Self.pageSelection(text),
              let ranks = Self.ordinals(in: selection, comparing: compare),
              ranks.isEmpty || !exact else { focus = .choose; return }
        let initialPage = pageNumber == 1 && ranks.isEmpty && language.workspace && !language.refersToList && !compare
        if let pageNumber, !initialPage {
            if ranks.count > 1, ranks.allSatisfy({ $0 <= HomeOverviewPage.limit }) {
                positions = ranks.map { $0 - 1 }
                positionPage = pageNumber
                focus = .detail
                return
            }
            guard !compare, ranks.count == 1, let rank = ranks.first, rank <= HomeOverviewPage.limit else {
                focus = .choose
                return
            }
            absolutePosition = (pageNumber - 1) * HomeOverviewPage.limit + rank - 1
            focus = .detail
            return
        }
        if ranks.contains(where: { $0 > HomeOverviewPage.limit }) {
            guard ranks.count == 1, let rank = ranks.first, !compare else { focus = .choose; return }
            absolutePosition = rank - 1
            focus = .detail
            return
        }
        positions = ranks.map { $0 - 1 }
        // Only after resolving explicit sources and positions can a
        // self-contained situation ask what to do first. A quantity in
        // such a statement is not a request to compare two Home items.
        if !retryAdvice && !replyCheck && deviceRole == nil && positions.isEmpty && (intent.independentScenario || intent.explainsProcess) {
            focus = .general
            return
        }
        let oneReference = intent.singleReference && !intent.wholeWorkspace &&
            (!intent.asksAboutStart || !language.workspace || language.refersToObject)
        if !exact && (retryAdvice || (oneReference && !intent.devicePopulation) || (replyCheck && !intent.devicePopulation && (!language.workspace || intent.earlierPopulation))) {
            focus = .detail
            return
        }
        if !positions.isEmpty || ((draftFollowUp || language.refersToList || language.wantsComparison) && !exact && !intent.devicePopulation) {
            focus = .detail
            return
        }
        let inclusive = intent.allStates
        statuses = inclusive || intent.checksNamedObject ? [] : (replyCheck ? intent.replyStates : language.states)
        let attention = actor == .user || (actor == nil && has("waiting")) ||
            has("automation", "connection", "自动化", "连接", "attention", "pending", "approval", "blocked",
                            "intervene", "needs me", "need me", "my input", "priority", "prioriti",
                            "do next", "待办", "待处理", "等我", "等待我", "要我", "待我", "需要处理", "需处理", "等待中", "需要我", "介入", "审批", "阻塞", "我来处理", "我处理", "需要我来",
                            "卡住", "先做", "先看", "先处理", "优先", "该做什么")
        // “Just the exceptions” restricts the answer, not the time span.
        recent = has("recent", "last 24 hours", "最近", "过去24小时", "过去 24 小时") ||
            text.range(of: #"\bjust (?:been |got )?(?:started|completed|finished|done|queued|failed|cancelled|submitted|changed)\b|刚刚?(?:已|才)?(?:完成|结束|做完|启动|运行|提交|排队|失败|变化)"#,
                       options: .regularExpression) != nil
        let progress = language.workspace || (exact && deviceRole != nil) || !statuses.isEmpty || has("task", "status", "progress", "device", "work from", "what changed",
            "working on", "how is", "how's", "how’s", "what about", "任务", "进度", "进展", "状态", "设备", "怎么样", "现状", "变化")
        if !initialPage && (progress || attention) && text.split(whereSeparator: { !$0.isLetter }).contains("first") {
            wantsPriority = true
        }
        // Test the predicate against the named task, including a
        // negative answer. A request to list pending approvals remains
        // an inbox filter, not an all-status lookup.
        if intent.checksNamedObject && !has("automation", "connection", "自动化", "连接") { focus = .progress }
        else if replyCheck && (language.workspace || intent.devicePopulation) { focus = .progress }
        else if inclusive || !statuses.isEmpty || (intent.genericList && !attention) { focus = .progress }
        else if compare && !exact && !language.workspace { focus = .detail; return }
        else if attention || wantsPriority { focus = .review }
        else if progress || exact { focus = .progress }
        else if HomeReplyHistory.freshTopic(question) || (has("为什么", "why") && intent.independentReason) { focus = .general; return }
        else if has("why", "next step", "that one", "what now", "tell me more", "为什么", "原因", "怎么办", "这项", "那个", "接下来", "下一步") {
            focus = .detail
            return
        } else {
            focus = .general
            return
        }
        if assignedTarget != nil || exact && (deviceRole == nil || participant != nil) { return }
        var rest = initialPage ? selection : (intent.combinesDevices ? intent.withoutDeviceQuantifier : text)
        if replyCheck && !initialPage {
            let subject = language.replyPopulation
            guard !subject.invalidCount else { focus = .choose; return }
            rest = subject.text
            expectedPopulation = subject.count
            if deviceRole != nil {
                rest = rest.replacingOccurrences(of: #"\b(?:entries|entry|group)\b|(?:这|那)?(?:一|整)(?:组|批)|(?:这|那)些"#, with: " ", options: .regularExpression)
            }
        }
        if writing {
            for phrase in ["帮我写", "写一份", "一份", "起草", "简报", "摘要", "汇总", "报告", "草稿", "关于", "所有", "全部"] {
                rest = rest.replacingOccurrences(of: phrase, with: " ")
            }
        }
        if language.workspace && countOnly && statuses == [.completed] {
            // Adverbial emphasis on the task status cannot turn the
            // completed-reply count into a delivery guarantee.
            rest = rest.replacing(/\b(?:actually|successfully)\b|实际(?:上)?|成功/, with: " ")
        }
        // Consume only modifiers immediately governing a recognized
        // state. Elsewhere the same words can be part of a device name.
        if !language.states.isEmpty {
            rest = rest.replacing(/\b(?:marked as|remain(?:s|ed)?)\s+(?=queued|failed|cancelled|canceled|completed|finished|scheduled|running|in progress)/, with: " ")
        }
        if rest.hasPrefix("check ") { rest.removeFirst(6) }
        if here { rest = rest.replacingOccurrences(of: "this mac", with: " ") }
        if host { rest = rest.replacingOccurrences(of: "host", with: " ") }
        if rest.contains(where: { !$0.isASCII }) {
            // Keep a source preposition separate from a preceding verb.
            // Longest-match removal of 列出来 would consume 来 in 列出来自.
            if deviceRole == .origin {
                rest = rest.replacingOccurrences(of: "来自", with: " 来自 ")
            }
            if deviceRole == .target {
                rest = rest.replacing(/(?:核对)?(?:目标设备|指定设备)(?:为|是)?/, with: " ")
            }
            for phrase in Self.chineseGrammar { rest = rest.replacingOccurrences(of: phrase, with: " ") }
        }
        if inclusive && language.workspace {
            // Keep any project, name or device constraint in the tail.
            rest = rest.replacingOccurrences(of: #"\band (?:indicate|mark|say which|show which|tell me which)\b"#,
                                              with: " ", options: .regularExpression)
        }
        let wordsLeft = rest.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter {
            !Self.grammar.contains($0) && !HomeWorkspaceLanguage.scopeTokens.contains($0) && !(writing && ["draft", "write", "compose", "summary", "report", "update", "on", "help"].contains($0))
        }
        if deviceRole != nil && participant == nil {
            let residue = wordsLeft.joined(separator: " ")
            if deviceRole == .origin, let argument = intent.sourceArgument, !argument.isEmpty,
               !language.unsupportedFilter, !language.negatesStatus {
                // A participant is one complete governed name. Unknown
                // extra words cannot silently disappear into that slot.
                let name = Set(argument.split(separator: " ").map(String.init))
                let outside = wordsLeft.filter { !name.contains($0) }
                let allowed: Set<String> = ["ones", "them", "each", "everyone", "entry", "entries", "group", "batch", "set",
                                            "start", "submit", "by", "from", "my", "on", "that", "these", "those", "那", "这", "其中"]
                participant = .named(outside.allSatisfy(allowed.contains) ? argument : residue)
            } else { participant = .named(residue) }
        } else if !exact {
            // A qualifier we cannot interpret in an all-tasks request
            // must not silently narrow it to a similarly named task.
            if (intent.genericList || inclusive) && !wordsLeft.isEmpty { focus = .choose; return }
            terms = wordsLeft
        }
    }

    static let grammar = Set("""
        a about active all already am an and any anything are attention been being blocked by canceled cancelled can changes changed
        comes completed currently device devices did do does doing done else failed failures failure finished first for
        from has have how hours i in initiated input intervene is it item items just last latest list me my need needs
        next now of on one ones or pending please prioritize priority progress progressing queue queued recent recently
        replies reply review requires require running s scheduled should show so started status still task tasks tell the their there
        these they this to underway up was waiting were what which why work working workspace wrapped you approval
        approvals 24 called computer executed submitted target targeting targeted at explain impact recommend step
        many count total number earliest deadline most urgent prioritize automation automations connection connections
        compare summarize summary match matches
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static let chineseGrammar = (HomeWorkspaceLanguage.scopeWords + [
        "只查", "任务中", "哪几项", "发出",
        "自动化", "连接", "一共", "共有", "总共", "多少项", "多少", "几项", "几个", "数量", "总数", "最紧急", "紧急", "最急", "最早", "所有", "全部",
        "要我", "等待", "需要处理", "需处理", "哪些事", "处理过", "任何", "过去 24 小时", "过去24小时", "有哪些", "有哪", "有没有", "哪些", "哪个",
        "解释一下", "解释", "说明", "原因", "影响", "建议", "哪一个", "什么", "怎么", "为什么", "怎么样", "下一步", "等我", "等待我", "等待中", "需要我", "该做什么",
        "先处理", "先做", "先看", "优先", "介入", "处理", "待办", "待我", "待", "审批", "确认", "阻塞", "卡住",
        "进度", "进展", "状态", "现状", "情况", "如何", "怎样", "现在", "当前", "正在执行", "运行中", "进行中", "排队", "队列",
        "已经完成", "已完成", "已经做完", "已做完", "已经结束", "已结束", "已经失败", "已失败",
        "已经取消", "已经排队", "已排队", "已安排", "已计划", "运行", "在跑", "完成", "做完", "结束", "失败", "出错", "已取消", "刚刚", "最近", "变化",
        "任务", "设备", "发起", "来自", "请问", "帮我", "看看", "这个", "还有", "目前", "正在", "刚", "在", "上", "有",
        "主机", "本机", "这台电脑", "目标设备", "指定设备", "执行",
        "的", "了", "呢", "吗", "和", "还", "都", "从", "请", "着", "由", "是", "哪项", "事情", "事项", "这台"
    ]).sorted { $0.count > $1.count }

    func matches(_ names: [String], origin: String?) -> Bool {
        func matches(_ label: String, _ term: String) -> Bool {
            exact ? label.localizedCaseInsensitiveCompare(term) == .orderedSame : label.localizedCaseInsensitiveContains(term)
        }
        if deviceRole == .origin, case .named(let name) = participant {
            guard let origin, Self.key(origin) == name else { return false }
        }
        return terms.allSatisfy { term in names.contains { matches($0, term) } }
    }

    static func key(_ label: String) -> String {
        label.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// Names are hints only. Resolve them to exactly one authorized device,
    /// then compare IDs even when a second device has the same display label.
    func resolveDevice(in state: ServerState, caller: UUID) -> UUID? {
        if deviceRole == .target, let assignedTarget { return assignedTarget }
        switch participant {
        case .caller: return caller
        case .host: return state.devices?.host
        case .named(let key):
            guard !key.isEmpty else { return nil }
            let matches = state.app.devices.filter { device in
                state.homeOverviewDeviceName(device.id).map(Self.key) == key
            }
            return matches.count == 1 ? matches[0].id : nil
        case nil: return nil
        }
    }

    func accepts(_ request: ContextRequest?, selected: UUID?) -> Bool {
        guard let deviceRole else { return true }
        guard let selected, let request else { return false }
        if let assignedTarget, request.deviceTurn?.target != assignedTarget { return false }
        if let intersectingTarget, request.deviceTurn?.target != intersectingTarget { return false }
        switch deviceRole {
        case .origin: return request.deviceID == selected
        case .target: return request.deviceTurn?.target == selected
        case .execution:
            guard let turn = request.deviceTurn, !turn.clarify, !turn.cloud else { return false }
            return (turn.target ?? turn.host) == selected
        }
    }
}

struct HomeOverviewRow: Sendable {
    let item: HomeAgentItem?
    let task: HomeOverviewTask?
    var eventZone: TimeZone?
    var calendarArea: UUID?
    var connectionMatch: HomeConnectionMatch?
}

struct HomeOverviewPage: Sendable {
    typealias Focus = HomeOverviewQuery.Focus
    static let limit = 8
    let focus: Focus
    var rows: [HomeOverviewRow] = []
    var hasMore = false
    var totalMatches: Int?
    var scope: HomeOverviewScope?
    var scopeEpochs: [ContextScope: UUID] = [:]
    // Only the host sees these. They cannot be used to open a task.
    var aggregateTasks: [UUID: Int] = [:]
    var aggregateItems = Set<String>()
    var issue: ScopeIssue?
    var countOnly = false
    var firstDeadline = false
    var wantsPriority = false
    var recent = false
    var continuation = false
    var refreshedSearch: Int?
    var targetFilter: Int?
    var originFilter: Int?
    var statusFilter: Int?
    var restrictions: HomeSearchRestrictions?
    var origins: [String: Int]?
    var namedLookup = false
    var hasUnverifiedTerms = false
    var replyCount: Int?
    // The original group may need a freshness check, but a general
    // instruction to look for receipts must not attach tasks as proof.
    static func receiptGuidance(changed: Bool = false) -> Self {
        var result = Self(.choose)
        result.receiptOnly = true
        if changed { result.issue = .changed }
        return result
    }

    var receiptOnly = false
    var needsExternalReceipt = false
    var coverageCursor: HomeOverviewCursor?
    var retryAdvice = false
    var status: WorkStatus?
    var relation: HomeOverviewQuery.Relation?
    var attentionQuery: HomeAttentionQuery?
    var deviceRole: HomeOverviewQuery.DeviceRole?
    // Set only while scanning rows authorized for this caller, before a
    // coverage check omits the answered rows. Never echo a proposed alias.
    var verifiedOrigin: String?
    var devicePrompt: HomeDevicePrompt?
    var unresolvedDevice: Bool { devicePrompt != nil }
    var pendingOrigin: HomeOverviewAnchor? { devicePrompt?.anchor }
    var pendingLookup: Int? { devicePrompt?.index }
    var priorPositions: [Int] = []

    init(_ focus: Focus, rows: [HomeOverviewRow] = []) {
        self.focus = focus
        self.rows = rows
    }
}

extension ServerState {
    /// Resolve ranking from this snapshot each time. A follow-up can reuse
    /// source identities and query scope, never prose from an earlier reply.
    func homeOverviewPage(question: String, snapshot: HomeAgentSnapshot, conversation: HomeAgentConversation,
                          device: UUID, now: Date, parsed: HomeTurnIntent? = nil,
                          confirmedRequery: Bool = false) -> HomeOverviewPage {
        guard snapshot.workspaceID == workspaceID, (try? requirePairedDevice(device)) != nil else { return .init(.choose) }
        let newTopic = HomeReplyHistory.freshTopic(question)
        let record = newTopic ? nil : homeAgent?.conversations.first { $0.owner == device && $0.value.id == conversation.id }
        let turn = parsed ?? homeTurn(question, initial: conversation.turns.isEmpty)
            .resolvingFollowUp(in: conversation, question: question, prior: record)
        let intent = turn.request
        var query = turn.query
        let items = snapshot.items
        func row(_ item: HomeAgentItem, resolved: HomeOverviewTask? = nil) -> HomeOverviewRow {
            let task = resolved ?? item.taskID.flatMap { homeRunOffset($0) }.flatMap {
                homeOverviewTask(at: $0, device: device, now: now)
            }
            var row = HomeOverviewRow(item: item, task: task)
            if item.kind == .meeting, let id = item.taskID,
               let link = homeEventLinks?[id], link.receipt == item.receiptID, link.visible(to: device),
               let checked = try? link.checked(task: id, in: self, now: now),
               checked.originalDate == item.previousEventDate, checked.date == item.eventDate,
               let dataset = components.datasets[checked.dataset],
               let events = dataset.records["events"], events.indices.contains(checked.offset),
               let zone = events[checked.offset]["timeZone"]?.stringValue {
                // Use only the zone of the verified event, never its title or body.
                row.eventZone = TimeZone(identifier: zone)
                row.calendarArea = dataset.area
            }
            return row
        }
        let bound = conversation.itemVersion
        func matches(_ candidate: HomeOverviewRow, _ query: HomeOverviewQuery, _ selected: UUID?) -> Bool {
            if let bound, candidate.item?.version != bound { return false }
            if selected != nil {
                guard let task = candidate.task,
                      query.accepts(context.requests[task.reference.taskID], selected: selected) else { return false }
            }
            let task = candidate.task
            switch query.exclusion {
            case .task(let id):
                guard let task, task.reference.taskID != id else { return false }
            case .status(let state):
                guard let task, task.status != state else { return false }
            case .origin(let id):
                guard let task, let request = context.requests[task.reference.taskID], request.deviceID != id else { return false }
            case .target(let id):
                guard let task, let turn = context.requests[task.reference.taskID]?.deviceTurn,
                      !turn.clarify, turn.target != id else { return false }
            case nil: break
            }
            let topic = [task?.title, task?.project, task?.area].compactMap { $0 }
            if let match = candidate.connectionMatch {
                return query.terms.isEmpty || match.count > 0
            } else {
                let names = (query.exact || selected != nil ? topic : task?.names ?? []) + (candidate.item?.sourceNames ?? [])
                return query.matches(names, origin: task?.origin)
            }
        }
        // Both the original and the narrowed population pass the same
        // per-task authorization path and ordered membership check.
        func projectTasks(_ query: HomeOverviewQuery,
                          parent: (search: HomeOverviewQuery, scope: HomeOverviewScope)?,
                          page initial: HomeOverviewPage, scan initialScan: HomeOverviewScan,
                          previous: HomeOverviewScope? = nil, rechecking: Bool = false,
                          excludingTitle: String? = nil, replacingFilter: Bool = false) -> HomeOverviewPage {
            var page = initial
            var omitted: UUID?
            var duplicate = false
            var confirmed = false
            var scan = initialScan
            let selected = query.resolveDevice(in: self, caller: device)
            // Filter inexpensive status and time fields before resolving a
            // message. A run waiting for input must also have a visible Home
            // source, never resurrect muted, dismissed, or snoozed reviews.
            let earliest = now.addingTimeInterval(-86_400)
            let index = HomeOverviewNames(in: self)
            let visible = Set(items.compactMap(\.taskID))
            let population = parent?.search ?? query
            let origin = population.resolveDevice(in: self, caller: device)
            if population.deviceRole != nil && origin == nil { return .init(.choose) }
            var proof = HomeOverviewScan(absolute: nil, start: 0)
            var original = HomeOverviewPage(.progress)
            // A replacement can have disjoint membership. Validate the old
            // and new searches in the same pass, resolving each allowed row once.
            func qualifies(_ run: Run, _ search: HomeOverviewQuery, _ id: UUID?) -> Bool {
                (search.statuses.isEmpty || search.statuses.contains(run.status))
                    && (!search.recent || (earliest...now).contains(run.updatedAt))
                    && search.accepts(context.requests[run.id], selected: id)
                    && (run.status != .waiting || visible.contains(run.id))
                    && (search.terms.isEmpty || index.mayMatch(search, run: run, in: self))
            }
            let offsets = runs.indices.filter { offset in
                let run = runs[offset]
                return qualifies(run, population, origin) || (replacingFilter && qualifies(run, query, selected))
            }.sorted { a, b in
                runs[a].updatedAt == runs[b].updatedAt ? a > b : runs[a].updatedAt > runs[b].updatedAt
            }
            for offset in offsets {
                let run = runs[offset]
                let item = run.status == .waiting ? items.first(where: { $0.taskID == run.id }) : nil
                guard (run.status != .waiting || item != nil),
                      let chat = index.chats[run.chatID],
                      let task = homeOverviewTask(at: offset, device: device, now: now, chatIndex: chat) else { continue }
                let candidate = item.map { row($0, resolved: task) } ?? .init(item: nil, task: task)
                if case .task(let id) = population.exclusion, id == run.id { confirmed = true }
                if replacingFilter {
                    if qualifies(run, population, origin), matches(candidate, population, origin) {
                        proof.add(candidate, to: &original, in: self)
                    }
                    guard qualifies(run, query, selected) else { continue }
                } else if parent != nil {
                    guard matches(candidate, population, origin) else { continue }
                    proof.add(candidate, to: &original, in: self)
                    if let excludingTitle, task.title?.localizedCaseInsensitiveCompare(excludingTitle) == .orderedSame {
                        duplicate = omitted != nil
                        omitted = run.id
                        continue
                    }
                    guard query.statuses.isEmpty || query.statuses.contains(run.status),
                          !query.recent || (earliest...now).contains(run.updatedAt) else { continue }
                }
                if matches(candidate, query, selected) { scan.add(candidate, to: &page, in: self) }
            }
            if let parent {
                proof.finish(&original, previous: parent.scope, rechecking: true, exact: population.exact)
                if original.scope != parent.scope {
                    var changed = HomeOverviewPage(.choose)
                    changed.issue = .changed
                    return changed
                }
            }
            if excludingTitle != nil {
                guard let omitted, !duplicate else { return .unverifiedDevice() }
                page.restrictions?.exclusion = .task(omitted)
            }
            if case .task = population.exclusion, !confirmed {
                var changed = HomeOverviewPage(.choose)
                changed.issue = .changed
                return changed
            }
            scan.finish(&page, previous: previous, rechecking: rechecking, exact: query.exact)
            return page
        }

        if turn.operation == .explanation { return .init(.general) }
        // A confirmed editor request names both final choices. Check the
        // old population and the new conditions against one live scan.
        if confirmedRequery, let pending = record?.pendingOrigin {
            guard pending.awaitingRole != nil, let prior = originalHomeSearch(pending.cursor, in: conversation, device: device),
                  query.focus == .progress, prior.statuses == query.statuses,
                  prior.exclusion == nil, prior.terms.isEmpty else { return .unverifiedDevice() }
            let selected = query.resolveDevice(in: self, caller: device)
            guard query.deviceRole == nil || selected != nil else { return .unverifiedDevice() }
            var page = HomeOverviewPage(.progress)
            page.deviceRole = query.deviceRole
            page.status = query.statuses.first
            page.restrictions = HomeSearchRestrictions(query: query, selected: selected)
            return projectTasks(query, parent: (prior, pending.scope), page: page,
                                scan: .init(absolute: nil, start: 0), replacingFilter: true)
        }
        func askForRole() -> HomeOverviewPage {
            guard let cursor = record?.overviewCursor, let scope = record?.overviewScope,
                  let selection = homeDeviceAnswer(intent, caller: device, resolvingRole: true),
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  !cursor.exceptions,
                  HomeMissingDevice(role: .origin, base: source).choosing(selection, in: self, caller: device) != nil,
                  HomeMissingDevice(role: .target, base: source).choosing(selection, in: self, caller: device) != nil
            else { return .unverifiedDevice() }
            query.participant = selection
            guard let id = query.resolveDevice(in: self, caller: device) else { return .init(.choose) }
            var waiting = HomeOverviewPage(.choose)
            waiting.devicePrompt = .previous(.init(scope: scope, cursor: cursor,
                awaitingRole: .init(turn: conversation.turns.count, id: id)))
            return waiting
        }
        // With no verified list there is nothing to amend. In particular
        // an unresolved prior route cannot become a general model answer
        // just because the follow-up is a device fragment.
        if let record, record.overviewCursor == nil, record.pendingLookup == nil,
           record.pendingOrigin == nil, record.lastWasDraft != true,
           record.generalIndices?.isEmpty != false, (record.generalTail ?? 0) == 0,
           bound == nil, turn.writing == .none, let previous = conversation.turns.last,
           intent.deviceOperand(in: self) != nil {
            let prior = homeTurn(previous.question, initial: conversation.turns.count == 1)
            if prior.request.invalidAssignment || prior.query.conflictingDeviceRoles ||
                prior.request.originClause.blocked || prior.request.containsTargetRestriction ||
                prior.query.deviceRole != nil { return .unverifiedDevice() }
        }
        // Route a replacement with a missing endpoint to the existing
        // two-step question. Never take it as the answer to a different
        // pending prompt or bind it to the caller by default.
        if turn.operation == .progress, turn.writing == .none,
           let record, let cursor = record.overviewCursor, bound == nil,
           (intent.rolelessReplacement != nil || (cursor.restrictions?.role == .origin &&
            cursor.restrictions?.assignedTarget != nil && intent.deviceOperand(in: self) != nil)),
           record.generalIndices?.isEmpty != false, (record.generalTail ?? 0) == 0 {
            guard cursor.restrictions?.role == .origin, cursor.restrictions?.assignedTarget != nil,
                  record.pendingLookup == nil, record.pendingOrigin == nil,
                  record.previousList == nil, record.lastWasDraft != true
            else { return .unverifiedDevice() }
            return askForRole()
        }
        func amend(_ edit: HomeListAmendment, at index: Int, anchor: HomeOverviewAnchor,
                   countOnly: Bool = false) -> HomeOverviewPage {
            let cursor = anchor.cursor
            guard !cursor.exceptions, let source = originalHomeSearch(cursor, in: conversation, device: device),
                  let changed = edit.applying(to: source, in: self, caller: device)
            else { return .unverifiedDevice() }
            let selected = changed.resolveDevice(in: self, caller: device)
            guard changed.deviceRole == nil || selected != nil else { return .unverifiedDevice() }
            var page = HomeOverviewPage(.progress)
            page.refreshedSearch = cursor.search
            page.originFilter = edit.role == .origin ? index : cursor.originFilter
            page.targetFilter = edit.role == .target ? index : cursor.targetFilter
            page.statusFilter = edit.role == nil ? index : cursor.statusFilter
            page.deviceRole = changed.deviceRole
            page.status = changed.statuses.count == 1 ? changed.statuses.first : nil
            page.recent = changed.recent
            page.countOnly = countOnly
            page.restrictions = HomeSearchRestrictions(query: changed, selected: selected)
            return projectTasks(changed, parent: (source, anchor.scope), page: page,
                                scan: .init(absolute: nil, start: 0), replacingFilter: true)
        }
        let roleAnswer = record?.pendingOrigin?.awaitingRole == nil ? nil : HomeListIntent.suppliedRole(question)
        // Resolve the hole before treating a role description as a new,
        // underspecified target query. Re-bind the prior alias as well as
        // the selected ID. No model text is used as a member or a filter.
        if bound == nil, turn.operation == .progress, turn.writing == .none,
           let pending = record?.pendingOrigin, let selected = pending.awaitingRole,
           pending.cursor.restrictions?.role == .origin, pending.cursor.restrictions?.assignedTarget != nil,
           let role = roleAnswer {
            guard conversation.turns.indices.contains(selected.turn),
                  let name = homeOverviewDeviceName(selected.id),
                  case .named(let key) = homeDeviceAnswer(HomeListIntent(conversation.turns[selected.turn].question),
                                                          caller: device, resolvingRole: true),
                  HomeOverviewQuery.key(name) == key else { return .unverifiedDevice() }
            return amend(.replace(role, selected.id), at: selected.turn, anchor: pending)
        }
        func countSelection(_ cursor: HomeOverviewCursor, scope: HomeOverviewScope,
                            pin: HomeSearchRestrictions) -> HomeOverviewPage {
            guard let source = originalHomeSearch(cursor, in: conversation, device: device),
                  source.focus == .progress, !source.replyCheck else { return .unverifiedDevice() }
            var page = HomeOverviewPage(.progress)
            page.countOnly = true
            page.deviceRole = source.deviceRole
            page.restrictions = pin
            page.refreshedSearch = cursor.search
            page.targetFilter = cursor.targetFilter
            page.originFilter = cursor.originFilter
            page.statusFilter = cursor.statusFilter
            return projectTasks(source, parent: (source, scope), page: page, scan: .init(absolute: nil, start: 0))
        }
        if bound == nil, turn.writing == .none, !conversation.turns.isEmpty,
           HomeRouteUpdate.recount(intent) {
            guard let record, let cursor = record.overviewCursor, let pin = cursor.restrictions,
                  let scope = record.overviewScope, !cursor.exceptions,
                  record.pendingLookup == nil, record.pendingOrigin == nil, record.previousList == nil,
                  record.lastWasDraft != true, record.generalIndices?.isEmpty != false,
                  (record.generalTail ?? 0) == 0,
                  intent.language.states.isEmpty || Set(pin.states) == intent.language.states
            else { return .unverifiedDevice() }
            return countSelection(cursor, scope: scope, pin: pin)
        }
        if let record, bound == nil, let cursor = record.overviewCursor,
           let pin = cursor.restrictions, pin.role != nil, !pin.states.isEmpty,
           turn.writing == .none, turn.operation == .progress || turn.operation == .receipt,
           let update = HomeRouteUpdate(question, in: self) {
            guard record.pendingLookup == nil, record.pendingOrigin == nil, !cursor.exceptions,
                  record.previousList == nil, record.lastWasDraft != true,
                  record.generalIndices?.isEmpty != false, (record.generalTail ?? 0) == 0,
                  let scope = record.overviewScope else { return .unverifiedDevice() }
            if let field = update.field {
                return amend(field, at: conversation.turns.count, anchor: .init(scope: scope, cursor: cursor),
                             countOnly: update.count)
            }
            guard update.count else { return .unverifiedDevice() }
            return countSelection(cursor, scope: scope, pin: pin)
        }
        if let record, bound == nil, let cursor = record.overviewCursor,
           turn.operation == .progress, turn.writing == .none,
           let edit = HomeListAmendment(question, in: self) {
            guard record.pendingLookup == nil, record.pendingOrigin == nil,
                  record.previousList == nil, record.lastWasDraft != true,
                  record.generalIndices?.isEmpty != false, (record.generalTail ?? 0) == 0,
                  let scope = record.overviewScope else { return .unverifiedDevice() }
            return amend(edit, at: conversation.turns.count, anchor: .init(scope: scope, cursor: cursor),
                         countOnly: query.countOnly || intent.language.asksForTotal)
        }
        // A fragment that explicitly restricts an earlier selection
        // cannot become an independent search if that selection was lost.
        if record?.overviewCursor == nil, record?.previousList == nil,
           !intent.quoted, turn.writing == .none, !conversation.turns.isEmpty,
           intent.subject.body.lowercased().contains(/^(?:limit|narrow|restrict) (?:that|those|the list) to\b/) {
            return .unverifiedDevice()
        }
        if let retained = turn.preservedRole {
            guard let prior = record?.overviewCursor?.restrictions, prior.role == .origin,
                  prior.device != nil, prior.assignedTarget != nil,
                  let changed = turn.releasedRole ?? intent.changedDevice, changed != retained,
                  turn.operation == .progress, record?.pendingOrigin == nil, record?.pendingLookup == nil
            else { return .unverifiedDevice() }
        }
        let edit = turn.filterEdit(in: question, previous: record?.overviewCursor?.restrictions?.exclusion)
        if turn.pairedStatus != nil {
            guard let field = intent.changedDevice, edit == nil, turn.operation == .progress,
                  record?.pendingOrigin == nil, record?.pendingLookup == nil,
                  intent.language.states.isEmpty, !intent.language.workspace,
                  field == .origin ? intent.originClause.name != nil : intent.assignedTarget != nil,
                  turn.update == (field == .origin ? .replaceOrigin : .replaceTarget)
            else { return .unverifiedDevice() }
        }
        if conversation.turns.isEmpty, bound == nil, turn.releasedRole == nil,
           case let .predicate(subject, predicate, false) = edit,
           var base = HomeTurnIntent.exclusionBase(subject),
           let excluded = homeExclusion(("", predicate), caller: device) {
            base.exclusion = excluded
            var page = HomeOverviewPage(.progress)
            page.countOnly = base.countOnly
            page.restrictions = HomeSearchRestrictions(query: base, selected: nil)
            return projectTasks(base, parent: nil, page: page, scan: .init(absolute: nil, start: 0))
        }
        if turn.releasedRole != nil || edit != nil {
            guard bound == nil, let cursor = record?.overviewCursor, let scope = record?.overviewScope,
                  !cursor.exceptions, record?.generalIndices?.isEmpty != false, (record?.generalTail ?? 0) == 0,
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  source.focus == .progress, !source.replyCheck else { return .unverifiedDevice() }
            var reduced = source
            var title: String?
            var refresh = false
            var prior: (search: HomeOverviewQuery, scope: HomeOverviewScope)? = (source, scope)
            var result = HomeOverviewPage(.progress)
            result.refreshedSearch = cursor.search
            result.originFilter = cursor.originFilter
            result.targetFilter = cursor.targetFilter
            result.statusFilter = cursor.statusFilter
            switch edit {
            case nil:
                guard let release = turn.releasedRole else { return .unverifiedDevice() }
                for field in [release, query.deviceRole].compactMap({ $0 }) {
                    guard let changed = turn.editing(field, of: reduced, in: self, caller: device)
                    else { return .unverifiedDevice() }
                    reduced = changed
                    if field == .origin { result.originFilter = conversation.turns.count }
                    else { result.targetFilter = conversation.turns.count }
                }
                guard reduced.deviceRole != nil || !reduced.statuses.isEmpty || reduced.exact else { return .unverifiedDevice() }
                // A wider population needs a fresh authorization pass.
                refresh = true
            case .unsupported: return .unverifiedDevice()
            case .status(let states):
                guard !source.exact, !source.retryAdvice, !states.isEmpty || !source.statuses.isEmpty
                else { return .unverifiedDevice() }
                reduced.statuses = states
                result.statusFilter = conversation.turns.count
                refresh = !source.statuses.isEmpty && (states.isEmpty || !states.isSubset(of: source.statuses))
            case .removeExclusion:
                guard source.exclusion != nil else { return .unverifiedDevice() }
                reduced.exclusion = nil
                refresh = true
            case .predicate(let subject, let predicate, let replacing):
                guard replacing == (source.exclusion != nil),
                      let omission = homeExclusion((subject, predicate), caller: device) else { return .unverifiedDevice() }
                reduced.exclusion = omission
                refresh = replacing
            case .title(let label):
                guard source.exclusion == nil, !source.exact,
                      intent.language.states.isEmpty || intent.language.states == source.statuses else { return .unverifiedDevice() }
                title = label
            case .refresh:
                guard source.exclusion != nil, intent.language.states.isEmpty || intent.language.states == source.statuses
                else { return .unverifiedDevice() }
                // Only an explicit refresh starts over. An edit still needs
                // a proof of the previous group, even if no row survives.
                prior = nil
                refresh = true
            }
            result.deviceRole = reduced.deviceRole
            result.countOnly = intent.language.asksForTotal || query.countOnly || (refresh && intent.language.text.contains("数"))
            result.namedLookup = source.exact
            result.recent = source.recent
            result.restrictions = HomeSearchRestrictions(query: reduced, selected: reduced.resolveDevice(in: self, caller: device))
            return projectTasks(reduced, parent: prior, page: result, scan: .init(absolute: nil, start: 0),
                                excludingTitle: title, replacingFilter: refresh && prior != nil)
        }
        // An unresolved target must stop both this projection and the
        // reuse of a wider cursor, even when the quoted title is unique.
        if intent.containsTargetRestriction && intent.assignedTarget == nil &&
           (query.deviceRole != .target || query.participant == nil) {
            if conversation.itemVersion == nil, let missing = homeMissingDevice(in: turn, caller: device) {
                return missing.waiting(for: conversation.turns.count, in: self, caller: device)
            }
            return .unverifiedDevice()
        }
        if conversation.itemVersion == nil, query.conflictingDeviceRoles,
           let missing = homeMissingDevice(in: turn, caller: device) {
            return missing.waiting(for: conversation.turns.count, in: self, caller: device)
        }
        if intent.originClause.blocked || query.conflictingDeviceRoles ||
            (intent.assignedTarget != nil && query.deviceRole != (intent.originClause.name == nil ? .target : .origin)) {
            return .unverifiedDevice()
        }
        if let bound {
            guard let source = items.first(where: { $0.version == bound }), !intent.subject.ambiguous else { return .init(.choose) }
            // The binding limits the candidate set. It cannot override a
            // different subject named in the current turn or lend it a draft.
            let selected = row(source)
            if let label = intent.subject.label {
                guard let title = selected.task?.title,
                      title.localizedCaseInsensitiveCompare(label) == .orderedSame else { return .init(.choose) }
            }
            if let predicate = query.attentionQuery, !predicate.accepts(source) { return .init(.choose) }
            if query.relation == nil && query.deviceRole == nil {
                var detail = HomeOverviewPage(query.focus == .change ? .change : .detail, rows: [selected])
                detail.retryAdvice = query.retryAdvice
                return detail
            }
        }
        // A successful ordinary answer may have its own numbered list.
        // Keep the verified cursor for an explicit return, never attach
        // that cursor to a bare ordinal in this other conversation.
        let general = (record?.generalTail ?? 0) > 0 || record?.generalIndices?.isEmpty == false
        if general, !intent.language.workspace, !intent.quoted, !intent.resumesInventory,
           query.deviceRole == nil, !query.replyCheck, query.relation == nil,
           !query.positions.isEmpty || query.absolutePosition != nil || query.countOnly ||
               intent.language.asksForTotal || query.focus == .more {
            return .init(.general)
        }
        let saved = record?.overviewCursor
        if intent.unfilledRole != nil {
            guard bound == nil else { return .unverifiedDevice() }
            if let missing = homeMissingDevice(in: turn, caller: device) {
                return missing.waiting(for: conversation.turns.count, in: self, caller: device)
            }
            guard let cursor = saved, let scope = record?.overviewScope,
                  let missing = homeSubsetDevice(in: turn, anchor: .init(scope: scope, cursor: cursor),
                                                 conversation: conversation, caller: device)
            else { return .unverifiedDevice() }
            return missing.waiting(for: conversation.turns.count, in: self, caller: device)
        }
        let changeTarget = record?.pendingLookup == nil && turn.updatesTarget(inList: saved != nil && !general)
        if changeTarget {
            guard saved != nil, bound == nil else { return .unverifiedDevice() }
            query.focus = .progress
        }
        let awaitingDevice = record?.pendingLookup != nil || record?.pendingOrigin != nil
        // A replacement must not fall through to an independent inventory
        // if its name or another clause could not be bound.
        if let field = intent.changedDevice, !awaitingDevice {
            guard saved != nil, !general, bound == nil, turn.operation == .progress else { return .unverifiedDevice() }
            if field == .origin {
                guard turn.update == .replaceOrigin, intent.originClause.name != nil,
                      intent.assignedTarget == nil, intent.sourceArgument != nil,
                      HomeListIntent.containsOnlyPredicates(intent.language.text) else { return .unverifiedDevice() }
            } else if !changeTarget { return .unverifiedDevice() }
        }
        let fixedOrigin = turn.writing == .none && turn.operation == .progress ? intent.sameOriginStatus : nil
        if fixedOrigin != nil || roleAnswer != nil { query.focus = .progress }
        // A device may itself have a name that looks like a task state.
        // Accept the complete name as an answer only to a pending device
        // prompt. An unrelated prompt does not start a new search.
        var directDevice = !newTopic && (awaitingDevice || intent.deviceAnswerOnly)
            ? homeDeviceAnswer(intent, caller: device) : nil
        if !newTopic, record?.pendingLookup != nil, turn.updatesTarget(), let id = intent.assignedTarget,
           let name = homeOverviewDeviceName(id) {
            directDevice = .named(HomeOverviewQuery.key(name))
        }
        if awaitingDevice && directDevice != nil { query.focus = .general }
        if !general, saved != nil, query.focus == .general, query.countOnly, query.deviceRole == nil,
           !intent.quoted, intent.language.text.wholeMatch(of: /(?:一?共|总共|合计)有?(?:多少|几)(?:个|项|条)?/) != nil {
            query.focus = .detail
            query.requiresList = true
        }
        if !awaitingDevice && directDevice != nil && query.focus == .general && saved == nil {
            return .init(.choose)
        }
        // A coverage check changes what to report, not which subjects
        // are permitted. Never upgrade a failed parse to the prior list.
        if query.focus == .choose {
            var page = HomeOverviewPage(.choose)
            if intent.wholeWorkspace, turn.writing == .compose { page.issue = .narrow }
            return page
        }
        if !intent.quoted, intent.language.awaitedActor == .other,
           intent.language.replyPredicate || intent.language.workspace || intent.language.refersToList ||
           (conversation.turns.last?.tasks != nil && !HomeReplyHistory.freshTopic(question)) {
            return .init(.choose)
        }
        var parent: (search: HomeOverviewQuery, scope: HomeOverviewScope)?
        var replacingFilter = false
        var targetFilter: Int?
        var baseSearch: Int?
        var addedFilter: Int?
        var statusFilter: Int?
        if newTopic && (query.focus == .detail || query.focus == .more) { return .init(.choose) }
        resolveHomeChoice(&query, intent: intent, record: record, conversation: conversation, device: device, now: now)
        if query.focus == .choose { return .init(.choose) }
        // An alias alone cannot distinguish the initiator from the
        // execution target. Preserve the cursor, but expose no rows until
        // a following message supplies the role and the search is rechecked.
        let dual = saved?.restrictions?.role == .origin && saved?.restrictions?.assignedTarget != nil
        // The unqualified correction retained an anchor only to bind a
        // concrete follow-up. A count or page cannot resolve that edit.
        if dual, !awaitingDevice, intent.changedDevice == nil, query.deviceRole == nil,
           query.countOnly || query.focus == .more || query.focus == .detail,
           let last = conversation.turns.last, last.tasks?.isEmpty != false,
           HomeListIntent(last.question).unspecifiedDeviceChange { return .unverifiedDevice() }
        if !newTopic, !awaitingDevice, dual, intent.nominalCorrection != nil,
           !intent.bareDeviceAnswer(directDevice) { return .unverifiedDevice() }
        if !newTopic, !awaitingDevice, query.focus == .general || (dual && intent.nominalCorrection != nil),
           intent.topicClarification != nil || (dual && intent.bareDeviceAnswer(directDevice)) {
            return askForRole()
        }
        let answering = awaitingDevice || (saved != nil && intent.deviceAnswerOnly &&
            (query.focus == .general || intent.originCorrection != nil))
        let supplied = answering ? directDevice : nil
        if let lookup = record?.pendingLookup, supplied != nil || turn.continuesPendingLookup {
            guard conversation.turns.indices.contains(lookup) else { return .unverifiedDevice() }
            let original = homeTurn(conversation.turns[lookup].question, initial: lookup == 0)
            let slot: HomeMissingDevice?
            if let subset = record?.pendingSubset {
                slot = homeSubsetDevice(in: original, anchor: subset, conversation: conversation, caller: device)
            } else {
                slot = homeMissingDevice(in: original, caller: device)
            }
            guard let missing = slot, missing.matches(record?.pendingRestrictions, in: self, caller: device)
            else { return .unverifiedDevice() }
            guard let supplied, let completed = missing.applying(supplied, reply: turn, in: self, caller: device) else {
                return missing.waiting(for: lookup, in: self, caller: device)
            }
            query = completed
            if let subset = missing.subset {
                parent = (missing.base, subset.scope)
                baseSearch = subset.cursor.search
                addedFilter = missing.role == .origin ? conversation.turns.count : subset.cursor.originFilter
                targetFilter = missing.role == .target ? conversation.turns.count : subset.cursor.targetFilter
                statusFilter = subset.cursor.statusFilter
            } else {
                baseSearch = lookup
                addedFilter = conversation.turns.count
            }
        }
        if let fixedOrigin {
            guard baseSearch == nil, !awaitingDevice, let cursor = saved, let scope = record?.overviewScope,
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  source.focus == .progress, !source.exact, source.deviceRole == .origin,
                  !cursor.exceptions, !source.replyCheck else { return .init(.choose) }
            parent = (source, scope)
            replacingFilter = !source.statuses.isEmpty && !source.statuses.contains(fixedOrigin)
            query = source
            query.statuses = [fixedOrigin]
            query.countOnly = turn.query.countOnly
            baseSearch = cursor.search
            addedFilter = cursor.originFilter
            statusFilter = conversation.turns.count
        }
        if baseSearch == nil, turn.update == .removeOrigin, let cursor = saved,
           !general, cursor.restrictions?.role == .origin {
            guard !awaitingDevice, let scope = record?.overviewScope,
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  source.focus == .progress, source.deviceRole == .origin, !cursor.exceptions,
                  let amended = turn.removingOrigin(from: source) else {
                var unavailable = HomeOverviewPage(.choose)
                unavailable.issue = .uncertainFilter
                return unavailable
            }
            parent = (source, scope)
            replacingFilter = true
            query = amended
            baseSearch = cursor.search
            addedFilter = conversation.turns.count
            statusFilter = cursor.statusFilter
        }
        if let roleAnswer, let pending = record?.pendingOrigin, let selected = pending.awaitingRole {
            let cursor = pending.cursor
            guard conversation.turns.indices.contains(selected.turn),
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  let name = homeDeviceAnswer(HomeListIntent(conversation.turns[selected.turn].question), caller: device, resolvingRole: true),
                  let amended = HomeMissingDevice(role: roleAnswer, base: source).choosing(name, in: self, caller: device),
                  (roleAnswer == .target ? amended.assignedTarget : amended.resolveDevice(in: self, caller: device)) == selected.id
            else { return .unverifiedDevice() }
            parent = (source, pending.scope)
            replacingFilter = roleAnswer == .target ? source.assignedTarget != nil : source.deviceRole == .origin
            query = amended
            baseSearch = cursor.search
            addedFilter = roleAnswer == .origin ? selected.turn : cursor.originFilter
            targetFilter = roleAnswer == .target ? selected.turn : cursor.targetFilter
            statusFilter = cursor.statusFilter
        }
        let replacesOrigin = supplied != nil || intent.originCorrection != nil || intent.amendsOrigin ||
            (query.deviceRole == .origin && intent.language.priorReplyGroup)
        let correction = replacesOrigin && roleAnswer == nil ? record?.pendingOrigin : nil
        if let pending = record?.pendingOrigin, correction == nil, roleAnswer == nil,
           intent.deviceAnswerOnly || intent.language.exceptionsOnly || intent.language.countOfSelection || intent.language.continuation {
            var waiting = HomeOverviewPage(.choose)
            waiting.deviceRole = .origin
            waiting.devicePrompt = .previous(pending)
            return waiting
        }
        let selectedReply = turn.target == .single && turn.operation == .replies && !query.replyCheck
        let coverage = turn.operation == .draft || selectedReply ? nil : HomeCoverageIntent.resolve(intent, query: query, cursor: correction?.cursor ?? record?.previousList?.cursor ?? saved)
        if coverage == .clarify { return .init(.choose) }
        let askedCount = query.replyCheck || coverage == .replies ? intent.language.replyPopulation : nil
        if askedCount?.invalidCount == true { return .init(.choose) }
        if coverage == .receipt && !intent.language.priorReplyGroup {
            return .receiptGuidance()
        }
        let groupCursor = record?.previousList?.cursor ?? saved
        if coverage != nil {
            // An exact lookup is a single object, even when the caller
            // subsequently uses a plural. It cannot stand in for a group.
            guard let cursor = groupCursor, conversation.turns.indices.contains(cursor.search),
                  HomeWorkspaceLanguage.subject(conversation.turns[cursor.search].question).label == nil else {
                return .init(.choose)
            }
            query.focus = .detail
            query.replyCheck = coverage != .receipt
            query.requiresList = true
            query.countOnly = false
            query.compare = false
            query.deviceRole = nil
        }
        // A restriction on “those” must prove the original population
        // before publishing a subset. An explicit refresh is a new scan.
        if changeTarget {
            guard baseSearch == nil, !awaitingDevice, coverage == nil,
                  let scope = record?.overviewScope, let cursor = saved, !cursor.exceptions,
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  let amended = turn.addingTarget(to: source) else { return .unverifiedDevice() }
            parent = (source, scope)
            replacingFilter = source.assignedTarget != nil && source.assignedTarget != amended.assignedTarget
            // A list reference can have a detail-shaped query with no
            // statuses. Use the independent state predicate from this edit.
            // The cursor already pins the resulting states across replay.
            query = amended
            if !intent.language.states.isEmpty {
                guard let narrowed = amended.filtering(by: intent.language.states) else { return .unverifiedDevice() }
                query = narrowed
            }
            baseSearch = cursor.search
            targetFilter = conversation.turns.count
            statusFilter = cursor.statusFilter
            addedFilter = cursor.originFilter
        }
        let explicitRole = query.deviceRole == .execution || query.deviceRole == .target
        let namedRefinement = query.deviceRole == .origin && intent.supplementsName && saved.map { cursor in
            conversation.turns.indices.contains(cursor.search) &&
                HomeWorkspaceLanguage.subject(conversation.turns[cursor.search].question).label != nil
        } == true
        // Sending is a possible side effect as well as an origin verb.
        // The verb alone cannot supply a device or proof of delivery.
        if turn.operation == .receipt && query.focus == .general {
            return .receiptGuidance()
        }
        let directAnswer = supplied != nil && intent.deviceAnswerOnly && !intent.language.refersToList
        let update = directAnswer ? HomeScopeUpdate.replaceOrigin : turn.update
        let independentSearch = saved == nil && !intent.language.refersToList &&
            (intent.language.workspace || !intent.language.states.isEmpty) && query.focus == .progress
        let useOrigin = !independentSearch && baseSearch == nil && coverage == nil && !explicitRole && !intent.devicePopulation &&
            (!intent.quoted || awaitingDevice && directAnswer) && !intent.wholeWorkspace && (directAnswer || correction != nil || namedRefinement || intent.amendsOrigin ||
                referringToHomeOrigin(intent, query: query) ||
                (update == .replaceOrigin && saved != nil && (!intent.language.workspace || intent.changedDevice == .origin) &&
                 (intent.originCorrection != nil || intent.sourceArgument != nil)))
        if useOrigin && query.focus != .more && query.focus != .change && !query.retryAdvice && query.positions.isEmpty && query.absolutePosition == nil {
            let anchor = correction ?? (query.replyCheck ? record?.previousList : nil)
            guard let cursor = anchor?.cursor ?? saved, let scope = anchor?.scope ?? record?.overviewScope,
                  let source = originalHomeSearch(cursor, in: conversation, device: device),
                  !query.replyCheck || !source.exact else { return .init(.choose) }
            guard var amended = narrowingHomeSearch(source, by: question, device: device, answer: supplied, parsed: turn) else {
                // Do not fall through to the unfiltered list on a later
                // “only exceptions”. Retain an anchor for a single device
                // correction only if no other new predicate would be lost.
                var waiting = HomeOverviewPage(.choose)
                waiting.devicePrompt = .restart(.origin)
                waiting.deviceRole = .origin
                if !query.recent && intent.language.states.isEmpty && !intent.quoted &&
                   !intent.language.unsupportedFilter && askedCount?.count == nil && !intent.groupsByOrigin {
                    var savedFilter = cursor
                    savedFilter.exceptions = query.replyCheck || correction?.cursor.exceptions == true
                    waiting.devicePrompt = .previous(.init(scope: scope, cursor: savedFilter))
                }
                return waiting
            }
            if correction?.cursor.exceptions == true { amended.replyCheck = true }
            parent = (source, scope)
            replacingFilter = source.deviceRole == .origin && (update == .removeOrigin ||
                update == .replaceOrigin && amended.resolveDevice(in: self, caller: device) != source.resolveDevice(in: self, caller: device))
            query = amended
            baseSearch = cursor.search
            addedFilter = conversation.turns.count
            statusFilter = cursor.statusFilter
        } else if coverage == .replies, let status = intent.replyStates.first {
            guard let cursor = groupCursor, let source = originalHomeSearch(cursor, in: conversation, device: device),
                  let filtered = source.filtering(by: [status]) else { return .init(.choose) }
            guard let scope = record?.previousList?.scope ?? record?.overviewScope else { return .init(.choose) }
            parent = (source, scope)
            query = filtered
            query.replyCheck = true
            query.countOnly = false
            baseSearch = cursor.search
            addedFilter = cursor.originFilter
            statusFilter = cursor.statusFilter ?? conversation.turns.count
        } else if baseSearch == nil && coverage == nil && !explicitRole && query.deviceRole == nil && query.positions.isEmpty && query.absolutePosition == nil,
                  !query.replyCheck && !query.retryAdvice && !query.currentPage && !query.compare,
                  !(query.countOnly && intent.language.asksForTotal),
                  query.focus == .general || query.focus == .detail || query.focus == .progress,
                  let cursor = saved, let status = intent.statusFollowUp {
            // Empty statuses mean “all” in a stored search. If there is
            // no common state, invalidate the old list before asking for
            // clarification so a later count cannot reuse its wider scope.
            guard let source = originalHomeSearch(cursor, in: conversation, device: device),
                  let filtered = source.filtering(by: [status]),
                  let scope = record?.overviewScope, intent.closedStateClause
            else { return .unverifiedDevice() }
            parent = (source, scope)
            let count = query.countOnly
            query = filtered
            query.countOnly = count
            baseSearch = cursor.search
            addedFilter = cursor.originFilter
            statusFilter = cursor.statusFilter ?? conversation.turns.count
        } else if query.focus == .general && (intent.statusFollowUp != nil ||
            (intent.unresolvedProgress && (saved != nil || intent.language.refersToList))) {
            return .init(.choose)
        }
        // Only apply the second edit if the complete device change
        // succeeded. A new state can leave the parent population.
        if let status = turn.pairedStatus {
            guard baseSearch != nil, query.focus == .progress, !query.exact, !query.retryAdvice else { return .unverifiedDevice() }
            if !query.statuses.isEmpty && !query.statuses.contains(status) { replacingFilter = true }
            query.statuses = [status]
            statusFilter = conversation.turns.count
        }
        // Never ignore an unresolved device constraint by replacing it
        // with the wider saved cursor during a count or a continuation.
        if !useOrigin && query.deviceRole != nil && (query.focus == .detail || query.focus == .more ||
            (query.focus == .general && (intent.language.refersToList || query.countOnly || intent.language.words.contains("which")))) {
            return .init(.choose)
        }
        let prior = general || newTopic ? nil : conversation.turns.last.map { homeTurn($0.question, initial: conversation.turns.count == 1) }
        // A failed device qualification is not a source. It may prevent
        // guessing an answer, but it can never supply missing filters.
        if query.focus == .general, saved == nil, let prior, prior.operation != .explanation,
           prior.query.deviceRole != nil || prior.query.conflictingDeviceRoles ||
                prior.request.unfilledRole != nil || prior.request.containsTargetRestriction,
           turn.continuesPendingLookup { return .unverifiedDevice() }
        let priorFocus = prior?.query.focus
        let fromList = priorFocus == .progress || priorFocus == .review || priorFocus == .more
        if query.focus == .general, fromList, query.implicitDraft {
            // An exact status check also uses .progress. It is not a list
            // to summarize, and an independent draft gets none of its rows.
            let single = prior?.query.exact == true && saved?.page == conversation.turns.indices.last &&
                saved?.shown == 1 && saved?.exceptions == false && conversation.turns.last?.tasks?.count == 1
            if !single || turn.operation != .draft || turn.target != .independent ||
                intent.language.workspace || HomeReplyHistory.dependsOnEarlierTurns(question) {
                var result = HomeOverviewPage(.choose)
                result.issue = .narrow
                return result
            }
        }
        if query.focus == .general && (intent.sourceArgument != nil || intent.originCorrection != nil ||
            query.deviceRole != nil || intent.originVerb) { return .init(.choose) }
        if query.focus == .general && (turn.target == .population || turn.target == .page || turn.target == .single) {
            return .init(.choose)
        }
        if query.focus == .general, !general, turn.operation == .progress, turn.writing == .none,
           saved?.restrictions?.role != nil || record?.pendingOrigin?.awaitingRole != nil,
           HomeRouteUpdate.attemptedEdit(intent, in: self) { return .unverifiedDevice() }
        if query.focus == .general || query.focus == .choose { return .init(query.focus) }
        if query.focus == .change {
            return items.count == 1 ? .init(.change, rows: [row(items[0])]) : .init(.choose)
        }

        let distribution = query.distribution
        let absolute = query.absolutePosition
        let refresh = query.refresh
        let continuation = query.focus == .more && !refresh
        let requestedCount = query.countOnly
        let comparing = query.compare
        let retry = query.retryAdvice
        var exceptions = query.replyCheck
        let groupCheck = coverage != nil || (exceptions && intent.language.priorReplyGroup)
        let whole = turn.target != .page && (groupCheck || turn.target != .single) &&
            query.focus == .detail && query.positions.isEmpty && absolute == nil && (fromList || exceptions || query.countOnly || groupCheck)
        if query.focus == .detail && absolute == nil && !whole {
            // A lone inbox item is not a selection. Only a bound action
            // or an actual reference in the conversation selects a source.
            guard !conversation.turns.isEmpty else { return .init(.choose) }
            var detail = homeOverviewDetail(query, conversation: conversation, items: items, device: device,
                                            now: now, replySelection: turn.replySelection)
            guard intent.verifiesReference(detail) else { return .init(.choose) }
            detail.retryAdvice = retry
            if query.currentPage {
                detail.countOnly = query.countOnly
                detail.totalMatches = detail.rows.count
            }
            for index in detail.rows.indices {
                if let item = detail.rows[index].item, item.kind == .meeting { detail.rows[index] = row(item) }
            }
            return detail
        }

        let rechecking = continuation || whole || absolute != nil
        var previous: HomeOverviewScope?
        var offset = 0
        var refreshedSearch: Int? = baseSearch
        if rechecking || refresh {
            let referringToList = whole && requestedCount && (intent.earlierPopulation || intent.language.refersToList)
            let group = coverage != nil || referringToList ? record?.previousList : nil
            guard let cursor = group?.cursor ?? saved, let scope = group?.scope ?? record?.overviewScope,
                  conversation.turns.indices.contains(cursor.search), cursor.shown >= 0 else { return .init(.choose) }
            guard let search = originalHomeSearch(cursor, in: conversation, device: device) else { return .init(.choose) }
            if whole && requestedCount {
                guard !intent.combinesDevices || search.deviceRole != .origin,
                      query.deviceRole == nil || query.deviceRole == search.deviceRole &&
                        query.resolveDevice(in: self, caller: device) == search.resolveDevice(in: self, caller: device)
                else { return .unverifiedDevice() }
                let predicate = intent.language.states
                if !predicate.isEmpty && predicate != search.statuses { return .init(.choose) }
            }
            addedFilter = cursor.originFilter
            statusFilter = cursor.statusFilter
            previous = scope
            query = search
            if refresh { refreshedSearch = cursor.search }
            if continuation {
                exceptions = cursor.exceptions
                offset = cursor.shown
            }
        }

        var page = HomeOverviewPage(absolute != nil || whole ? .detail : query.focus)
        if coverage != nil {
            page.coverageCursor = groupCursor
            page.receiptOnly = coverage == .receipt
        }
        page.continuation = continuation
        page.refreshedSearch = refreshedSearch
        page.targetFilter = targetFilter ?? (baseSearch != nil || rechecking || refresh ? saved?.targetFilter : nil)
        page.originFilter = addedFilter
        page.statusFilter = statusFilter
        if distribution {
            guard query.focus == .progress else { return .init(.choose) }
            page.origins = [:]
        }
        page.retryAdvice = retry
        if exceptions && query.focus != .progress { return .init(.choose) }
        // An empty authorized inbox proves the zero independently of
        // any unrecognized filler. A requested device still needs a match.
        page.namedLookup = query.exact
        page.hasUnverifiedTerms = !query.exact && !query.terms.isEmpty && !(query.focus == .review && items.isEmpty)
        page.wantsPriority = query.wantsPriority && absolute == nil && !whole
        page.countOnly = !exceptions && absolute == nil && (whole ? requestedCount : query.countOnly)
        var scan = HomeOverviewScan(absolute: absolute, start: offset)
        page.relation = query.relation
        page.attentionQuery = query.attentionQuery
        page.deviceRole = query.deviceRole
        if query.statuses.count == 1 { page.status = query.statuses.first }
        let selected = query.resolveDevice(in: self, caller: device)
        if query.deviceRole != nil && selected == nil {
            page.devicePrompt = .restart(query.deviceRole)
            if !rechecking, parent == nil, baseSearch == nil, bound == nil,
               let missing = homeMissingDevice(in: turn, caller: device) {
                return missing.waiting(for: conversation.turns.count, in: self, caller: device)
            }
            return page
        }
        if exceptions { page.replyCount = 0 }
        page.restrictions = HomeSearchRestrictions(query: query, selected: selected)
        page.recent = query.recent
        func include(_ candidate: HomeOverviewRow) {
            if matches(candidate, query, selected) { scan.add(candidate, to: &page, in: self) }
        }
        if query.focus == .review || bound != nil {
            var matches: [String: HomeConnectionMatch] = [:]
            if (query.relation == .crossArea || !query.terms.isEmpty) && items.contains(where: { $0.kind == .connection }) {
                matches = homeConnectionMatches(items, for: device, now: now) {
                    !query.terms.isEmpty && query.matches([$0], origin: nil)
                }
            }
            let prior = conversation.turns.last?.itemVersions
            let ordered = query.wantsPriority ? items.sorted {
                ($0.homeDecisionDeadline ?? .distantFuture) < ($1.homeDecisionDeadline ?? .distantFuture)
            } : items
            for item in ordered {
                if query.attentionQuery?.accepts(item) == false { continue }
                if let bound, item.version != bound { continue }
                var candidate = row(item)
                if item.kind == .connection {
                    candidate.connectionMatch = matches[item.version]
                    if !query.terms.isEmpty && candidate.connectionMatch == nil { continue }
                }
                if let relation = query.relation {
                    if relation == .advancedEvent, bound == nil, !continuation,
                       let prior, !prior.contains(item.version) { continue }
                    guard candidate.proves(relation) else { continue }
                }
                include(candidate)
            }
            scan.finish(&page, previous: previous, rechecking: rechecking, exact: query.exact)
            if page.receiptOnly { return .receiptGuidance(changed: page.issue == .changed) }
            if ((whole && comparing && !exceptions && page.rows.count < 2) || (retry && page.rows.count != 1)) && page.issue == nil { return .init(.choose) }
            return page
        }

        page = projectTasks(query, parent: parent, page: page, scan: scan, previous: previous,
                            rechecking: rechecking, replacingFilter: replacingFilter)
        if page.receiptOnly { return .receiptGuidance(changed: page.issue == .changed) }
        if let expected = askedCount?.count ?? query.expectedPopulation, page.issue == nil, page.totalMatches != expected {
            var uncertain = HomeOverviewPage(.choose)
            uncertain.issue = .uncertainFilter
            return uncertain
        }
        if ((whole && comparing && !exceptions && page.rows.count < 2) || (retry && page.rows.count != 1)) && page.issue == nil { return .init(.choose) }
        return page
    }
}

private extension HomeOverviewRow {
    func proves(_ relation: HomeOverviewQuery.Relation) -> Bool {
        guard let item else { return false }
        if relation == .advancedEvent { return item.kind == .meeting && calendarArea != nil }
        switch item.kind {
        case .dependency:
            // The signed handoff excludes same-Area delivery. A request
            // originating outside every Area still isn't cross-Area.
            return relation == .any || item.areaID != nil
        case .meeting:
            guard let calendarArea else { return false }
            return relation == .any || (item.areaID != nil && item.areaID != calendarArea)
        case .connection:
            guard item.count > 1, item.connectionID != nil else { return false }
            return relation == .any || connectionMatch?.crossArea == true
        case .approval, .waiting: return relation == .any && item.blockedCount > 0
        case .automation: return false
        }
    }
}

/// Use cheap names only to rule out unrelated runs before checking input
/// digests. Every remaining result must pass the full task and label checks.
private struct HomeOverviewNames {
    private(set) var chats: [UUID: Int] = [:]
    private var devices: [UUID: String] = [:]

    init(in state: ServerState) {
        // Index identities only. Defer all title reads until the initiating
        // device, chat scope and source metadata have passed their checks.
        for index in state.app.chats.indices {
            let chat = state.app.chats[index]
            if chat.archivedAt == nil { chats[chat.id] = index }
        }
        for device in state.app.devices { devices[device.id] = state.homeOverviewDeviceName(device.id) }
    }

    func mayMatch(_ query: HomeOverviewQuery, run: Run, in state: ServerState) -> Bool {
        guard let request = state.context.requests[run.id], request.handoffDigest == nil,
              state.context.traces[run.id]?.restricted != true, let index = chats[run.chatID],
              let scope = state.homeFactGrant(run, in: state.app.chats[index]), !state.homeMemoryPaused(scope)
        else { return false }
        let project = state.app.projects.first { $0.id == scope.projectID }
        let area = state.app.areas.first { $0.id == scope.areaID }
        let origin = devices[request.deviceID]
        var names = [state.app.chats[index].title, project?.name, area?.name, origin].compactMap { $0 }
        if let id = request.deviceTurn?.target, let target = devices[id] { names.append(target) }
        return query.matches(names, origin: origin)
    }
}
