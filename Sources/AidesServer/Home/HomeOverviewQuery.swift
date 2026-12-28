import AidesCore
import Foundation

/// Queries operate on typed facts. No question, prior answer or matched
/// string can make a source eligible or change a task.
struct HomeOverviewQuery {
    enum Focus: Equatable, Sendable {
        case general, review, progress, detail, choose, change, more
    }

    let focus: Focus
    var statuses = Set<WorkStatus>()
    var terms: [String] = []
    var positions: [Int] = []
    var compare = false
    var recent = false
    private var exact = false
    private var fromDevice = false

    init(_ question: String) {
        // A quoted title may itself contain words like "running" or "first".
        var body = question
        for (start, end) in [("“", "”"), ("\"", "\""), ("「", "」"), ("《", "》")] {
            guard let a = body.range(of: start), let b = body[a.upperBound...].range(of: end) else { continue }
            let name = String(body[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            terms = [name]
            exact = true
            body.removeSubrange(a.lowerBound..<b.upperBound)
            break
        }
        let text = body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        func has(_ phrases: String...) -> Bool { phrases.contains { text.contains($0) } }
        let draftFollowUp = has("about it", "about them", "for this one", "针对这", "关于这")
        if !draftFollowUp && ["write ", "translate ", "draft ", "rewrite ", "compose ", "写一", "翻译", "帮我写", "起草", "改写"]
            .contains(where: { text.hasPrefix($0) }) {
            focus = .general
            return
        }
        fromDevice = has("from ", "initiated by", "started by", "来自", "发起")
        if ["ok", "okay", "yes", "sure", "go ahead", "do it", "approve", "approve it",
            "好", "可以", "好的", "同意", "确认", "通过", "执行", "批准", "就这样", "继续吧"].contains(text)
            || has("帮我批准", "替我", "帮我执行", "全部批准", "approve all", "send it", "cancel the task")
            || ["approve ", "please approve ", "cancel ", "retry ", "pause ", "批准", "确认执行", "暂停", "重试"]
                .contains(where: { text.hasPrefix($0) }) {
            focus = .change
            return
        }
        if ["还有哪些", "还有什么", "还有吗", "其他呢", "其他的呢", "还有哪些任务", "下一页", "更多", "what else", "more",
            "any others", "show more", "which others", "what about the others", "next page"].contains(text) {
            focus = .more
            return
        }
        let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth"]
        let numbers = ["一", "二", "三", "四", "五", "六", "七", "八"]
        compare = has("compare", "these two", "both of", "between them", "difference", "which of them",
                      "比较", "两项", "这两个", "它们", "区别", "这几项", "这些", "哪项更")
        let words = Set(text.split { !$0.isLetter }.map(String.init))
        let numeric = text.components(separatedBy: "第").dropFirst().compactMap { Int($0.prefix(while: \.isNumber)) }
        if numeric.contains(where: { $0 < 1 || $0 > ordinals.count }) {
            focus = .choose
            return
        }
        for index in ordinals.indices {
            let word = ordinals[index]
            if has("第\(numbers[index])", "the \(word) one", "the \(word) task", "the \(word) item")
                || numeric.contains(index + 1)
                || text == word || text == "the \(word)" || text == "\(word) one"
                || (compare && words.contains(word)) {
                positions.append(index)
            }
        }
        if !positions.isEmpty || draftFollowUp {
            focus = .detail
            return
        }
        if !has("等待运行") && has("running", "in progress", "underway", "active tasks", "运行", "进行中", "在跑", "正在执行") {
            statuses.insert(.running)
        }
        if has("finished", "completed", "done", "wrapped up", "完成", "结束", "做完") { statuses.insert(.completed) }
        if has("queue", "排队", "队列", "等待运行") { statuses.insert(.queued) }
        if has("scheduled", "已安排", "已计划") { statuses.insert(.scheduled) }
        if has("failed", "failure", "失败", "出错") { statuses.insert(.failed) }
        if has("canceled", "cancelled", "取消了", "已取消") { statuses.insert(.cancelled) }
        let attention = has("attention", "waiting", "pending", "approval", "blocked",
                            "intervene", "needs me", "need me", "my input", "first", "priority", "prioriti",
                            "do next", "待办", "待处理", "等我", "等待我", "要我", "待我", "需要处理", "需处理", "等待中", "需要我", "介入", "审批", "阻塞",
                            "卡住", "先做", "先看", "先处理", "优先", "该做什么")
        if attention, !statuses.isEmpty { statuses.insert(.waiting) }
        recent = has("just ", "recent", "last 24 hours", "刚", "最近", "过去24小时", "过去 24 小时")
        let progress = !statuses.isEmpty || has("task", "status", "progress", "device", "work from", "what changed",
            "working on", "how is", "how's", "how’s", "what about", "任务", "进度", "进展", "状态", "设备", "怎么样", "变化")
        if !statuses.isEmpty { focus = .progress }
        else if compare && !exact { focus = .detail; return }
        else if attention { focus = .review }
        else if progress { focus = .progress }
        else if has("why", "next step", "that one", "what now", "tell me more", "为什么", "原因", "怎么办", "这项", "那个", "接下来", "下一步") {
            focus = .detail
            return
        } else {
            focus = .general
            return
        }
        if exact { return }
        var rest = text
        if text.hasPrefix("check ") { rest.removeFirst(6) }
        for phrase in Self.chineseGrammar { rest = rest.replacingOccurrences(of: phrase, with: " ") }
        terms = rest.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !Self.grammar.contains($0) }
    }

    private static let grammar = Set("""
        a about active all am an and any anything are attention blocked by canceled cancelled can changes changed
        comes completed currently device devices did do does doing done else failed failures failure finished first for
        from has have how hours i in initiated input intervene is it item items just last latest list me my need needs
        next now of on one ones or pending please prioritize priority progress progressing queue queued recent recently
        replies reply review requires require running s scheduled should show so started status still task tasks tell the their there
        these they this to underway up was waiting were what which why work working workspace wrapped you approval
        approvals 24
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let chineseGrammar = [
        "要我", "等待", "需要处理", "需处理", "哪些事", "处理过", "任何", "过去 24 小时", "过去24小时", "有哪些", "有哪", "有没有", "哪些", "哪个",
        "哪一个", "什么", "怎么", "为什么", "怎么样", "下一步", "等我", "等待我", "等待中", "需要我", "该做什么",
        "先处理", "先做", "先看", "优先", "介入", "处理", "待办", "待我", "待", "审批", "确认", "阻塞", "卡住",
        "进度", "进展", "状态", "情况", "如何", "现在", "当前", "正在执行", "运行中", "进行中", "排队", "队列",
        "已安排", "已计划", "运行", "在跑", "完成", "做完", "结束", "失败", "出错", "已取消", "刚刚", "最近", "变化",
        "任务", "设备", "发起", "来自", "请问", "帮我", "看看", "这个", "还有", "目前", "正在", "刚", "在", "上", "有",
        "的", "了", "呢", "吗", "和", "还", "都", "从", "请", "着", "由", "是", "哪项", "事情", "事项", "这台"
    ].sorted { $0.count > $1.count }

    func matches(_ names: [String], origin: String?) -> Bool {
        func matches(_ label: String, _ term: String) -> Bool {
            exact ? label.localizedCaseInsensitiveCompare(term) == .orderedSame : label.localizedCaseInsensitiveContains(term)
        }
        if fromDevice && !terms.isEmpty {
            guard let origin, terms.contains(where: { matches(origin, $0) }) else { return false }
        }
        return terms.allSatisfy { term in names.contains { matches($0, term) } }
    }

}

struct HomeOverviewRow: Sendable {
    let item: HomeAgentItem?
    let task: HomeOverviewTask?
}

struct HomeOverviewPage: Sendable {
    typealias Focus = HomeOverviewQuery.Focus
    static let limit = 8
    let focus: Focus
    var rows: [HomeOverviewRow] = []
    var hasMore = false
    var recent = false
    var continuation = false
    var status: WorkStatus?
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
                          device: UUID, now: Date) -> HomeOverviewPage {
        var query = HomeOverviewQuery(question)
        let items = snapshot.items
        func row(_ item: HomeAgentItem) -> HomeOverviewRow {
            let task = item.taskID.flatMap { homeRunOffset($0) }.flatMap {
                homeOverviewTask(at: $0, device: device, now: now)
            }
            return HomeOverviewRow(item: item, task: task)
        }
        if let bound = conversation.itemVersion, let source = items.first(where: { $0.version == bound }) {
            return .init(query.focus == .change ? .change : .detail, rows: [row(source)])
        }
        if query.focus == .general || query.focus == .choose { return .init(query.focus) }
        if query.focus == .change {
            return items.count == 1 ? .init(.change, rows: [row(items[0])]) : .init(.choose)
        }

        if query.focus == .detail {
            guard !conversation.turns.isEmpty else {
                if query.positions.isEmpty, items.count == 1 { return .init(.detail, rows: [row(items[0])]) }
                return .init(.choose)
            }
            return homeOverviewDetail(query, conversation: conversation, items: items, device: device, now: now)
        }

        let continuation = query.focus == .more
        var seenItems = Set<String>()
        var seenTasks = Set<UUID>()
        if continuation {
            for turn in conversation.turns.reversed() {
                seenItems.formUnion(turn.itemVersions ?? [])
                seenTasks.formUnion((turn.tasks ?? []).map(\.taskID))
                let earlier = HomeOverviewQuery(turn.question)
                if earlier.focus == .review || earlier.focus == .progress {
                    query = earlier
                    break
                }
                if earlier.focus == .general { break }
            }
            guard query.focus != .more else { return .init(.choose) }
        }

        var page = HomeOverviewPage(query.focus)
        if query.statuses.count == 1 { page.status = query.statuses.first }
        page.recent = query.recent
        page.continuation = continuation
        func include(_ candidate: HomeOverviewRow) -> Bool {
            let names = (candidate.task?.names ?? []) + (candidate.item?.sourceNames ?? [])
            guard query.matches(names, origin: candidate.task?.origin) else { return true }
            guard page.rows.count < HomeOverviewPage.limit else { page.hasMore = true; return false }
            page.rows.append(candidate)
            return true
        }
        if query.focus == .review {
            for item in items where !seenItems.contains(item.version) {
                if !include(row(item)) { break }
            }
            return page
        }

        // Filter inexpensive status and time fields before resolving a
        // message. A run waiting for input must also have a visible Home
        // source, never resurrect muted, dismissed, or snoozed reviews.
        let earliest = now.addingTimeInterval(-86_400)
        let matches = query.terms.isEmpty ? nil : HomeOverviewNames(in: self)
        let offsets = runs.indices.filter { offset in
            let run = runs[offset]
            return (query.statuses.isEmpty || query.statuses.contains(run.status))
                && (!query.recent || (earliest...now).contains(run.updatedAt))
                && !seenTasks.contains(run.id)
                && (matches?.mayMatch(query, run: run, request: context.requests[run.id]) ?? true)
        }.sorted { a, b in
            runs[a].updatedAt == runs[b].updatedAt ? a > b : runs[a].updatedAt > runs[b].updatedAt
        }
        for offset in offsets {
            let run = runs[offset]
            let item = run.status == .waiting ? items.first(where: { $0.taskID == run.id }) : nil
            guard (run.status != .waiting || item != nil),
                  let task = homeOverviewTask(at: offset, device: device, now: now) else { continue }
            if !include(.init(item: item, task: task)) { break }
        }
        return page
    }
}

/// Use cheap names only to rule out unrelated runs before checking input
/// digests. Every remaining result must pass the full task and label checks.
private struct HomeOverviewNames {
    private var chats: [UUID: [String]] = [:]
    private var devices: [UUID: String] = [:]

    init(in state: ServerState) {
        var areas: [UUID: String] = [:]
        var projects: [UUID: Project] = [:]
        for area in state.app.areas { areas[area.id] = area.name }
        for project in state.app.projects { projects[project.id] = project }
        for chat in state.app.chats where chat.archivedAt == nil {
            let project = chat.projectID.flatMap { projects[$0] }
            let area = (chat.areaID ?? project?.areaID).flatMap { areas[$0] }
            chats[chat.id] = [chat.title, project?.name, area].compactMap { $0 }
        }
        for device in state.app.devices { devices[device.id] = state.homeOverviewDeviceName(device.id) }
    }

    func mayMatch(_ query: HomeOverviewQuery, run: Run, request: ContextRequest?) -> Bool {
        guard let request, var names = chats[run.chatID] else { return false }
        let origin = devices[request.deviceID]
        if let origin { names.append(origin) }
        if let id = request.deviceTurn?.target, let target = devices[id] { names.append(target) }
        return query.matches(names, origin: origin)
    }
}
