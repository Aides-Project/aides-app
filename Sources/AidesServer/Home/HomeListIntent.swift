import AidesCore
import Foundation

/// Scope and operation are independent. A request for every job is not a
/// title search. An explicit quote, in contrast, is always a literal label.
struct HomeListIntent {
    let language: HomeWorkspaceLanguage
    let quoted: Bool
    private let endsInQuestion: Bool

    init(_ question: String) {
        let parsed = HomeWorkspaceLanguage.subject(question)
        let raw = parsed.body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        endsInQuestion = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).last.map { "？?".contains($0) } ?? false
        let inventory = parsed.label == nil ? HomeWorkspaceLanguage(raw).outputInventory : nil
        language = HomeWorkspaceLanguage(parsed.label == nil ? HomeWorkspaceLanguage.selection(inventory ?? raw) : raw)
        quoted = parsed.label != nil
    }

    private func has(_ phrases: String...) -> Bool {
        phrases.contains { language.text.contains($0) }
    }

    var wholeWorkspace: Bool {
        guard language.workspace, !quoted else { return false }
        return !language.words.isDisjoint(with: ["all", "every", "entire", "whole", "everything", "full"]) ||
            has("所有", "全部", "整个", "每个", "每一", "全量", "全工作区")
    }

    var genericList: Bool {
        guard wholeWorkspace, !language.unsupportedFilter else { return false }
        return !has("named ", "called ", "matching ", "containing ", "about ", "relating to ", "title ",
                    "project ", "area ", "for the project", " titled", "名为", "名称", "包含文字", "标题", "有关", "项目", "领域")
    }

    var groupsByOrigin: Bool {
        guard has("发起", "提交", "来源", "来自", "origin", "initiated", "submitted", "from", "per device", "by device"),
              has("各自", "分别", "各有", "各发", "按", "分布", "每台", "多少台", "每个设备", "哪些设备",
                  "breakdown", "break down", "per device", "by device", "each device", "which devices", "how many devices")
        else { return false }
        return !has("按时间", "按先后", "按照顺序")
    }

    var originVerb: Bool {
        !language.words.isDisjoint(with: ["initiate", "initiated", "submit", "submitted", "launched", "originate",
            "originated", "originating", "created", "raised", "requested"]) ||
            has("started by", "started on", "sent by", "来自", "发起", "提交", "创建", "发出")
    }

    var localDevice: Bool {
        has("本机", "这台设备", "这台电脑", "当前设备", "this computer", "this mac", "this device", "current device") ||
            (language.words.contains("here") && (originVerb || language.words.contains("started")))
    }

    var amendsOrigin: Bool {
        guard !quoted, !groupsByOrigin, !language.allDevices, !language.continuation else { return false }
        let cue = originVerb || has("from ", "这台") || localDevice
        guard cue else { return false }
        let reference = language.refersToList || has("其中", "只看", "仅看", "只要", "我指", "是指", "我要的是", "那台",
            "i mean", "the one", "the ones", "those from", "of them", "of these", "within", "among", "of the two",
            "which one", "the entry", "that entry", "the item", "this list", "that list")
        if reference { return true }
        guard !language.workspace, language.states.isEmpty, !has("work from", "progress", "进展", "进度") else { return false }
        return originVerb || localDevice || has("how many", "多少", "几个") ||
            ["from ", "only from ", "来自", "从", "这台", "本机"].contains(where: language.text.hasPrefix)
    }

    /// The selected population and additional facts requested about it
    /// have different scopes. Count the population before displaying an
    /// attribute of its members. A restrictive clause still narrows it.
    var allStates: Bool {
        guard language.workspace, !quoted else { return false }
        if language.inclusiveScope { return true }
        let words = language.words
        if words.contains("otherwise") && words.contains("or") { return true }
        guard wholeWorkspace else { return false }
        if !words.isDisjoint(with: ["even", "including", "included", "too", "also"]) {
            // "all completed tasks, even the old ones" still restricts
            // status. Check whether the first clause already did so.
            let clause = language.text.prefix { !",.?!;，。！？；".contains($0) }
            let base = HomeWorkspaceLanguage(String(clause))
            if base.states.isEmpty || (base.words.contains("even") && !base.words.contains("only")) { return true }
        }
        return has("no matter ", "not limited ", "not restrict", "all kinds of status", "regardless ",
                   "and indicate ", "and mark ", "and say which", "and show which", "and tell me which",
                   "do not limit ", "don’t limit ", "don't limit ", "no status filter")
    }

    var pageOnly: Bool {
        has("本页", "这页", "这一页", "当前页", "this page", "current page")
    }

    var lastOnPage: Bool {
        has("最后一项", "最后一条", "最后一个", "末项", "最末", "last one", "last item", "last task", "last entry", "last result")
    }

    var asksAboutStart: Bool {
        has("开始了吗", "启动了吗", "开始了没", "动起来了吗", "执行了吗", "has it started", "has that started", "did it start",
            "already started", "started yet", "is it running")
    }

    var singleReference: Bool {
        language.refersToObject || asksAboutStart ||
            language.text.range(of: #"\b(?:this (?:item|entry)|that one|(?:for|about) it|for (?:this|that) one)\b"#,
                                options: .regularExpression) != nil || has("它开始", "它已经", "这项", "那项", "这一件", "那一条", "该项", "为它", "给它", "围绕它")
    }

    var independentScenario: Bool {
        guard !quoted, !language.workspace, !language.refersToList, !singleReference,
              !has("刚才", "之前的", "previous", "above", "先前", "上次", "上页", "审批", "发起", "设备", "device", "order by") else { return false }
        let question = language.text.firstIndex(where: { $0 == "?" || $0 == "？" })
        guard endsInQuestion || question != nil else { return false }
        let statement = language.text[..<(question ?? language.text.endIndex)]
        return statement.contains("。") || statement.contains(". ") || statement.contains("\n")
    }
}

extension ServerState {
    /// Re-resolve an explicit source refinement on every page. The saved
    /// input is an index into a private turn, never a cached device grant.
    func referringToHomeOrigin(_ intent: HomeListIntent, query: HomeOverviewQuery) -> Bool {
        let phrase = intent.language
        guard !intent.quoted, !intent.groupsByOrigin, !phrase.allDevices,
              !phrase.continuation, !HomeReplyHistory.freshTopic(phrase.text),
              phrase.refersToList || !phrase.workspace,
              phrase.refersToList || query.countOnly || phrase.words.contains("ones") || phrase.words.contains("one") ||
                phrase.words.contains("list") || phrase.words.contains("origin") ||
                (query.deviceRole == .origin && phrase.words.contains("which")) else { return false }
        if phrase.words.contains("device") || intent.localDevice { return true }
        let line = " " + HomeOverviewQuery.key(phrase.text) + " "
        return app.devices.contains { row in
            guard let name = homeOverviewDeviceName(row.id) else { return false }
            let alias = HomeOverviewQuery.key(name)
            return !alias.isEmpty && line.contains(" " + alias + " ")
        }
    }

    func narrowingHomeSearch(_ prior: HomeOverviewQuery, by text: String, device: UUID) -> HomeOverviewQuery? {
        guard prior.focus == .progress, prior.deviceRole == nil || prior.deviceRole == .origin else { return nil }
        var source = HomeOverviewQuery(text)
        let intent = HomeListIntent(text)
        if intent.localDevice { source.participant = .caller }
        if source.resolveDevice(in: self, caller: device) == nil {
            let phrase = HomeWorkspaceLanguage.subject(text).body.lowercased()
            let matches = app.devices.compactMap { row -> String? in
                guard let name = homeOverviewDeviceName(row.id), !name.isEmpty,
                      let range = phrase.range(of: name.lowercased()) else { return nil }
                // A known short alias cannot stand in for a longer
                // unknown alias, e.g. "Studio" inside "Studio West".
                let rest = phrase.replacingCharacters(in: range, with: " ")
                let words = rest.split(whereSeparator: { !$0.isASCII || !$0.isLetter && !$0.isNumber })
                let syntax = HomeWorkspaceLanguage.scopeTokens.union(HomeOverviewQuery.grammar).union([
                    "mean", "meant", "m", "asking", "two", "within", "among", "them", "entry", "launch", "initiate",
                    "raised", "requested", "originated", "start", "whose", "specifically", "subset", "filter",
                    "narrow", "create", "we"])
                guard words.allSatisfy({ syntax.contains(String($0)) }) else { return nil }
                return name
            }
            guard matches.count == 1, let label = matches.first else { return nil }
            source.participant = .named(HomeOverviewQuery.key(label))
        }
        guard let id = source.resolveDevice(in: self, caller: device),
              prior.deviceRole == nil || prior.resolveDevice(in: self, caller: device) == id else { return nil }
        var result = prior
        result.deviceRole = .origin
        result.participant = source.participant
        result.countOnly = source.countOnly
        return result
    }

    func originalHomeSearch(_ cursor: HomeOverviewCursor, in conversation: HomeAgentConversation, device: UUID) -> HomeOverviewQuery? {
        guard conversation.turns.indices.contains(cursor.search) else { return nil }
        let base = HomeOverviewQuery(conversation.turns[cursor.search].question, initial: cursor.search == 0)
        guard base.focus == .review || base.focus == .progress else { return nil }
        guard let index = cursor.originFilter else { return base }
        guard conversation.turns.indices.contains(index) else { return nil }
        return narrowingHomeSearch(base, by: conversation.turns[index].question, device: device)
    }
}
