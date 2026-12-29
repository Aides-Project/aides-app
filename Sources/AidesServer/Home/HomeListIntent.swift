import AidesCore
import Foundation

/// Scope and operation are independent. A request for every job is not a
/// title search. An explicit quote, in contrast, is always a literal label.
struct HomeListIntent {
    let language: HomeWorkspaceLanguage
    let subject: (body: String, label: String?, ambiguous: Bool)
    let quoted: Bool
    let independentInventory: Bool
    private let endsInQuestion: Bool

    let originClause: HomeOriginClause
    // Preserve the edited field before assignment consumes its operand.
    // An assignment in a standalone search carries no such operation.
    let changedDevice: HomeOverviewQuery.DeviceRole?

    let assignedTarget: UUID?
    let invalidAssignment: Bool
    let unfilledRole: HomeOverviewQuery.DeviceRole?

    static var deviceReplacement: Regex<Substring> {
        /(?:please )?(?:set|change|switch) (?:the )?(?:target|origin)(?: device)?(?: filter)? to\s+|请?(?:把|将)?(?:目标|发起)(?:设备|端)?(?:改为|改成|换成)\s*/
    }

    init(_ question: String, devices: [(id: UUID, name: String)] = []) {
        let input = HomeReplyHistory.afterTopicBoundary(question) ?? question
        // A role noun can be the predicate of a named device. Only a
        // complete two-role route proven against the current inventory
        // takes precedence over an otherwise unbound description.
        let missing = HomeOriginClause.unfilledOperand(in: input)
        let pair = missing == nil || devices.isEmpty ? nil : HomeOriginClause.route(
            input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".?!。！？"))),
            devices: devices)
        let remainder = pair == nil ? missing : nil
        unfilledRole = remainder?.role
        let parsed = HomeWorkspaceLanguage.subject(remainder?.text ?? input)
        subject = parsed
        var raw = parsed.body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if !parsed.ambiguous, parsed.label == nil, let request = Self.returnedRequest(raw) { raw = request }
        if !parsed.ambiguous { raw = Self.scopedBody(raw) }
        // The object of "from" can be a prior result set. Bind that
        // reference before trying to resolve either device name.
        if !parsed.ambiguous, parsed.label == nil, !devices.isEmpty, raw.contains(HomeOriginClause.targetPrefix) {
            raw = raw.replacing(/^(?:from|in|within) (?:the )?(?:previous|earlier) (?:results|list)\b/, with: "of those")
                .replacing(/^(?:从|在)(?:刚才|上次|之前)(?:列出)?的?(?:结果|清单|列表)[里中](?:筛[选出])?/, with: "这批")
        }
        if !parsed.ambiguous, parsed.label == nil, let prefix = raw.prefixMatch(of: Self.deviceReplacement) {
            let origin = prefix.output.contains("origin") || prefix.output.contains("发起")
            changedDevice = origin ? .origin : .target
            // Reuse normal role binding. Only the operator is canonicalized,
            // so both the full device name and every qualifier must parse.
            raw.replaceSubrange(prefix.range, with: origin ? "from " : "assigned to ")
        } else { changedDevice = nil }
        let assignment = pair ?? (devices.isEmpty ? nil : HomeOriginClause.assignment(raw, devices: devices))
        switch assignment {
        case let .resolved(source, id):
            originClause = source
            assignedTarget = id
            invalidAssignment = false
        default:
            originClause = HomeOriginClause(raw, aliases: devices.map(\.name))
            assignedTarget = nil
            invalidAssignment = assignment != nil || (remainder != nil && unfilledRole == nil)
        }
        raw = originClause.predicate
        // The responder is not the task's originating device. Keep a
        // separate device qualifier if the sentence contains both.
        // Normalize a negative resultative verb as a failure predicate.
        // “Not finished” has no such implication and remains ambiguous.
        if raw.contains("没") || raw.contains("未") {
            raw = raw.replacing(/(?:没能?|未能)(?:做|办|跑|执行)(?:成功|成)(?![功为])/, with: "失败")
        }
        let original = raw
        if parsed.label == nil {
            let clause = HomeWorkspaceLanguage(raw)
            if (clause.workspace || clause.replyPredicate) && !Self.groupsByOrigin(clause) {
                raw = HomeWorkspaceLanguage.normalizingInitiator(in: raw)
            }
        }
        let before = HomeWorkspaceLanguage(original)
        // A bare universal quantifier does not give an unknown subject
        // (e.g. "all projects") authority to replace the previous list.
        let taskSubject = before.workspace || !before.words.isDisjoint(with: ["item", "items", "entries"])
        let prior = before.refersToList || (before.priorReplyGroup &&
            !before.text.contains(/(?:事项|任务)(?:里|中)[，,]?\s*每一[条项]/))
        independentInventory = taskSubject && raw != original && !prior
        if parsed.label == nil && HomeWorkspaceLanguage(raw).replyPredicate {
            let author = #"\bfrom (?:(?:the |an? |my )?assistant|you)\b"#
            let remainder = raw.replacingOccurrences(of: author, with: " ", options: .regularExpression)
            raw = HomeWorkspaceLanguage(remainder).replyPredicate ? remainder :
                raw.replacingOccurrences(of: author, with: "assistant", options: .regularExpression)
        }
        endsInQuestion = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).last.map { "？?".contains($0) } ?? false
        let inventory = parsed.label == nil ? HomeWorkspaceLanguage(raw).outputInventory : nil
        language = HomeWorkspaceLanguage(parsed.label == nil ? HomeWorkspaceLanguage.selection(inventory ?? raw) : raw)
        quoted = parsed.label != nil
    }

    /// Preserve the explicit return even when the remaining operation
    /// has the same wording as a bare follow-up to an ordinary answer.
    var resumesInventory: Bool {
        guard !quoted, !subject.ambiguous else { return false }
        return Self.returnedRequest(subject.body.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))) != nil
    }

    private static func returnedRequest(_ text: String) -> String? {
        let revisit = /^(?:(?:go\s+)?back to (?:the |our )?(?:previous |earlier |last )?(?:task |job )?list|回到(?:刚才|之前|上次|前面)?的?(?:任务)?(?:清单|列表))[\s,，。.:：]+/
        guard let prefix = text.firstMatch(of: revisit) else { return nil }
        let rest = String(text[prefix.range.upperBound...])
        let follow = HomeWorkspaceLanguage(rest)
        guard follow.asksForTotal || follow.continuation ||
                HomeOverviewQuery.ordinals(in: rest, comparing: false)?.isEmpty == false else { return nil }
        return rest
    }

    private func has(_ phrases: String...) -> Bool {
        phrases.contains { language.text.contains($0) }
    }

    var wholeWorkspace: Bool {
        guard language.workspace, !quoted else { return false }
        return !language.words.isDisjoint(with: ["all", "every", "entire", "whole", "everything", "full"]) ||
            has("所有", "全部", "整个", "每个", "每一", "全量", "全工作区")
    }

    /// Asking if a named item reached a state is different from asking
    /// for records in that state. An affirmative filter would hide every
    /// other possible answer, even another item with the same title.
    var checksNamedObject: Bool {
        guard quoted else { return false }
        let text = language.text
        return text.contains(/^(?:has|have|had|did|does|do|is|are|was|were)\b/) ||
            text.contains(/是否|是不是|有没有|还是|了没有|了没|[吗么呢]$/)
    }

    /// A definite singular reference can supply the missing origin
    /// of a named lookup. A new inventory cannot inherit that name.
    var supplementsName: Bool {
        guard !quoted, !wholeWorkspace, !groupsByOrigin, !language.allDevices,
              language.states.isEmpty, !language.checksReplies else { return false }
        return clarifyingDevice != nil ||
            language.text.contains(/^(?:the|that|this) (?:one|task|job|entry|item)\b/) ||
            language.text.contains(/(?:这|那)一?[个项条](?:任务)?$/)
    }

    var genericList: Bool {
        guard wholeWorkspace, !language.unsupportedFilter else { return false }
        return !has("named ", "called ", "matching ", "containing ", "about ", "relating to ", "title ",
                    "project ", "area ", "for the project", " titled", "名为", "名称", "包含文字", "标题", "有关", "项目", "领域")
    }

    var groupsByOrigin: Bool { Self.groupsByOrigin(language) }

    private static func groupsByOrigin(_ clause: HomeWorkspaceLanguage) -> Bool {
        func has(_ phrases: String...) -> Bool { phrases.contains { clause.text.contains($0) } }
        guard has("发起", "提交", "来源", "来自", "origin", "initiated", "submitted", "from", "per device", "by device"),
              has("各自", "分别", "各有", "各发", "按", "分布", "每台", "多少台", "每个设备", "哪些设备",
                  "breakdown", "break down", "per device", "by device", "each device", "which devices", "how many devices")
        else { return false }
        return !has("按时间", "按先后", "按照顺序")
    }

    var originVerb: Bool {
        !language.words.isDisjoint(with: ["initiate", "initiated", "submit", "submitted", "launched", "originate",
            "originated", "originating", "created", "raised", "requested"]) ||
            has("started by", "started on", "sent by", "来自", "发起", "提交", "创建", "发出", "发来")
    }

    var localDevice: Bool {
        has("本机", "这台设备", "这台电脑", "当前设备", "this computer", "this mac", "this device", "current device") ||
            (language.words.contains("here") && (originVerb || language.words.contains("started")))
    }

    /// The prior inventory is identified by its subject, not merely by
    /// an article before "tasks". Keep the source qualifier independent.
    var earlierPopulation: Bool {
        if language.words.contains("workspace") || has("工作区") { return false }
        if language.priorReplyGroup { return true }
        let words = language.words
        return !words.isDisjoint(with: ["list", "tasks", "jobs"]) &&
            (!words.isDisjoint(with: ["whole", "entire", "previous", "earlier", "original", "above"]) ||
             (!words.isDisjoint(with: ["we", "you", "i"]) && !words.isDisjoint(with: ["looked", "saw", "listed", "displayed", "showed"])))
    }

    var devicePopulation: Bool {
        if originClause.blocked || language.text.contains(/\b(?:these|those|them)\b|其中|刚才|上次|上一|原清单/) { return false }
        if language.checksReplies && !language.waitingForUser && explicitOriginGroup { return true }
        if independentInventory && language.checksReplies && !singleReference { return true }
        guard !quoted, !singleReference, language.checksReplies, !language.waitingForUser,
              originVerb || localDevice || has("from "), !groupsByOrigin,
              !has("from the list", "from that list", "from this list", "from the group") else { return false }
        // A quantified subject introduced by the device owns its
        // scope. A device supplied inside an earlier set refines that set.
        if !has("其中", "刚才", "上一", "原清单") &&
            language.text.range(of: #"(?:发起|提交|来自|创建)[^，。！？]{0,16}的(?:这|那)?一?(?:组|批|些|全部任务|所有任务)"#,
                                options: .regularExpression) != nil { return true }
        if language.refersToList || has("其中", "刚才", "上一", "原清单", "those", "these", "of them", "this group", "in that list") {
            return false
        }
        return language.workspace || !language.words.isDisjoint(with: ["all", "every", "each", "entries", "items", "group"]) ||
            has("组", "批", "全部", "每项", "都")
    }

    /// In a clarification the title is already bound. Read the entire
    /// subject of the origin verb; a longer device label, negation or
    /// conjunction must not collapse into a known shorter device name.
    var clarifyingDevice: String? {
        guard !quoted, originVerb, language.states.isEmpty, !language.checksReplies else { return nil }
        let line = language.text
        let clause = /^(?:(?:我?(?:指|说|要|问)(?:的)?(?:是)?|[只就仅]看)\s*)?(?:由|从|在)?\s*(.+?)\s*上?(?:发起|提交|创建|发出)(?:的)?(?:[那这]?一?[个项条件份]?)?(?:任务)?$/
        guard let match = line.wholeMatch(of: clause) else { return nil }
        return HomeOverviewQuery.key(String(match.1))
    }

    /// A bare correction is meaningful only while the last request is
    /// explicitly waiting for an origin. Never search an inventory by
    /// the remaining words in a correction.
    var originCorrection: String? {
        guard !quoted, !language.workspace, language.states.isEmpty, !language.replyPredicate,
              !language.unsupportedFilter, !language.continuation else { return nil }
        if changedDevice == .origin, let name = originClause.name { return name }
        // A device can be supplied as a nominal correction or as the
        // subject of a source assertion. Keep its complete argument. An
        // exact unique authorized alias is still required by the host.
        let line = language.text
        // In a restrictive nominal clause the final particle modifies
        // the omitted task noun. Keep it in a bare device name.
        if let match = line.wholeMatch(of: /(?:只|仅)(?:看|算|查)(?:来源|发起(?:端|设备))(?:为|是)\s*(.+?)\s*的/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let match = line.wholeMatch(of: /(?:(?:the )?(?:source|origin|originating device) (?:is|was)\s+|(?:只(?:看|算))?(?:来源|发起(?:端|设备))(?:换成|改成|为|是)\s*)(.+)/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let match = line.wholeMatch(of: /^(?:就|只看|只算)\s*(.+?)\s*那台$/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let match = line.wholeMatch(of: /(?:the )?(.+?) (?:is|was) the (?:source|origin|originating device)/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let nominalCorrection { return nominalCorrection }
        let expression = /^(?:(?:only )?from\s+|(?:来自|从)\s*)(.+)$/
        guard let value = language.text.wholeMatch(of: expression) else { return nil }
        return HomeOverviewQuery.key(String(value.1))
    }

    /// "I meant X" can repair a single slot but cannot tell two
    /// already-bound roles apart. Keep the same noun when replaying.
    var nominalCorrection: String? {
        let expression = /(?:i (?:mean|meant)\s+|我?(?:指|说|问)(?:的)?是\s*)(.+)/
        guard let value = language.text.wholeMatch(of: expression) else { return nil }
        return HomeOverviewQuery.key(String(value.1))
    }

    /// A device slot without an endpoint cannot be an origin correction.
    /// Keep the entire operand. Only the live alias table can bind it.
    var rolelessReplacement: String? {
        guard !quoted, !subject.ambiguous, subject.body.utf8.count <= 512 else { return nil }
        let text = subject.body.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".。?!？！")))
        let command = /(?:(?:please )?(?:set|change|switch) (?:the )?device(?: filter)? to\s+|请?(?:把|将)?设备(?:条件|筛选)?(?:改为|改成|换成)\s*)(.+)/
        return text.wholeMatch(of: command).map { String($0.1) }
    }

    /// An elliptical question about one device supplies just the value,
    /// never the role. Require an entire paired alias after the operator.
    /// Use this only with a verified two-ended list or its saved prompt.
    func deviceOperand(in state: ServerState) -> String? {
        guard !quoted, !subject.ambiguous, subject.body.utf8.count <= 512 else { return nil }
        if let named = rolelessReplacement { return named }
        let raw = subject.body.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".。?!？！")))
        let value = raw
            .replacing(/^(?:(?:what|how) about |and |(?:(?:can we |please )?(?:switch|change) to )|那?(?:换成?|改成|改为|改查)\s*)/, with: "")
            .replacing(/(?: instead|\s*的?(?:呢|看看)|\s*的)$/, with: "")
            .trimmingCharacters(in:.whitespaces)
        guard !value.isEmpty, value != raw || endsInQuestion else { return nil }
        let devices = HomeCorrectionDevices(in: state).devices
        // A longer literal alias takes precedence over treating part of
        // its name as an operator.
        if devices.contains(where: { $0.name.lowercased() == raw }) { return raw }
        return devices.contains(where: { $0.name.lowercased() == value }) ? value : nil
    }

    /// A topic correction supplies a noun, not a device role. Only the
    /// caller's current search can make the distinction relevant.
    var topicClarification: String? {
        guard !quoted, !originVerb, !endsInQuestion, !language.workspace, language.states.isEmpty,
              !language.replyPredicate, !language.unsupportedFilter, !language.continuation else { return nil }
        let roleless = /(?:i(?:['’]m| am) (?:referring to|(?:talking|asking) about|speaking of)|(?:我)?(?:刚才)?(?:提到|提及|问到|说到)的?是)\s*(.+)/
        guard let match = language.text.wholeMatch(of: roleless) else { return nil }
        return HomeOverviewQuery.key(String(match.1))
    }

    /// When asked for a device, a short nominal answer is an attempted
    /// lookup even if it is unknown. Keep it out of free-form inference.
    func bareDeviceAnswer(_ selection: HomeOverviewQuery.Participant?) -> Bool {
        guard case .named(let key) = selection else { return false }
        return nominalCorrection == key || HomeOverviewQuery.key(subject.label ?? language.text) == key
    }

    var deviceAnswerOnly: Bool { deviceFragment(whileWaiting: false) }

    func deviceFragment(whileWaiting: Bool) -> Bool {
        if originCorrection != nil || clarifyingDevice != nil || localDevice { return true }
        let body = language.text
        if quoted { return body.isEmpty }
        // A tentative name may end in a question mark, but a second
        // sentence or a new question is not part of a device name.
        let tentativeName = whileWaiting && !body.contains(/[.!?]\s/) &&
            language.words.isDisjoint(with: ["who", "what", "why", "where", "when", "which", "how"])
        guard !language.workspace, language.states.isEmpty, !language.replyPredicate,
              !endsInQuestion || tentativeName, !HomeReplyHistory.freshTopic(body), !independentReason,
              HomeWriting(question: body) == .none else { return false }
        return !body.isEmpty && body.count <= 80 && body.split(whereSeparator: { $0.isWhitespace }).count <= 5 &&
            body.allSatisfy { $0.isLetter || $0.isNumber || $0.isWhitespace || "-_.'’".contains($0) }
    }

    var amendsOrigin: Bool {
        guard !quoted, !groupsByOrigin, !language.allDevices, !language.continuation else { return false }
        if originClause.name != nil && restrictsList { return true }
        let cue = originVerb || has("from ", "这台") || localDevice
        guard cue else { return false }
        let reference = language.priorReplyGroup || has("其中", "只看", "仅看", "只要", "我指", "是指", "我要的是", "那台",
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

    /// A demonstrative with a singular classifier refers to one visible
    /// object. A plural page is not a substitute for that object.
    var pointsToEarlierObject: Bool {
        guard !quoted, !language.refersToList, !language.wantsComparison else { return false }
        return language.text.range(of: #"(?:刚才?|先前|前面|上面|之前|方才|上回|上次)[^，。？！,?!]{0,10}(?:这|那|该)一?[件项条笔单张个份次](?![些们])"#,
                                   options: .regularExpression) != nil
    }

    var singleReference: Bool {
        language.refersToObject || pointsToEarlierObject || asksAboutStart ||
            language.text.range(of: #"\b(?:this (?:item|entry)|that one|(?:for|about) it|for (?:this|that) one)\b"#,
                                options: .regularExpression) != nil || has("它开始", "它已经", "这项", "那项", "这一件", "那一条", "该项", "为它", "给它", "围绕它")
    }

    /// A bare "why?" depends on the chosen item. A causal question
    /// with its own subject need not import old task references.
    var independentReason: Bool {
        let line = language.text
        guard !quoted, !language.workspace, !language.refersToList, !singleReference, !language.replyPredicate,
              !HomeReplyHistory.dependsOnEarlierTurns(line), !unresolvedProgress,
              !has("它", "这", "那", "该", "刚", "原", "我", "问你", "审批", "设备", "执行", "消息", "结果", "设置", "操作", "没有", "没能", "未能"),
              language.words.isDisjoint(with: ["they", "he", "she", "this", "my", "our", "device", "message", "result", "action"]) else { return false }
        if let why = line.range(of: "为什么") {
            return line[..<why.lowerBound].filter(\.isLetter).count >= 2 && !line[why.upperBound...].isEmpty
        }
        return line.range(of: #"^why (?:do|does|are|is) (?:an? |the )?\p{L}+ \p{L}+"#, options: .regularExpression) != nil
    }

    /// A request to explain a process with an explicit subject does not
    /// acquire the last workspace item just because it begins with “how is”.
    var explainsProcess: Bool {
        guard !quoted, !language.workspace, !language.refersToList, !singleReference, !language.replyPredicate,
              !has("它", "这", "那", "我的", "刚才", "设备", "审批", "任务", "进度", "进展"),
              language.words.isDisjoint(with: ["this", "that", "it", "its", "my", "our", "these", "those", "they",
                                               "device", "progress", "status", "approval"]) else { return false }
        let line = language.text
        return line.contains(/^how (?:is|are) (?:an? |the )?[\p{L}-]+(?: [\p{L}-]+){0,3} [\p{L}]+ed(?: by | to | in | from | through |$)/) ||
            line.contains(/^(?:请解释一下|解释一下)?为什么\p{Han}{2,}(?:能|会|可以|需要)/)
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
    /// Match a short answer only when the caller has a pending question.
    /// Do not resolve partial aliases, a second filter or a changed topic.
    func homeDeviceAnswer(_ intent: HomeListIntent, caller: UUID, resolvingRole: Bool = false) -> HomeOverviewQuery.Participant? {
        guard !HomeReplyHistory.freshTopic(intent.language.text) else { return nil }
        // While answering a device question, a complete paired alias
        // takes precedence over interpreting any of its words as filters.
        if let name = resolvingRole ? intent.deviceOperand(in: self) : intent.rolelessReplacement {
            guard resolvingRole, HomeCorrectionDevices(in: self).devices.contains(where: { $0.name.lowercased() == name })
            else { return nil }
            return .named(HomeOverviewQuery.key(name))
        }
        let raw = intent.subject.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !intent.quoted, !raw.isEmpty, !intent.subject.ambiguous {
            let names = app.devices.filter { device in
                (try? requirePairedDevice(device.id)) != nil &&
                    homeOverviewDeviceName(device.id)?.localizedCaseInsensitiveCompare(raw) == .orderedSame
            }
            if names.count == 1 { return .named(HomeOverviewQuery.key(raw)) }
        }
        guard !intent.language.unsupportedFilter, !intent.language.continuation else { return nil }
        if intent.localDevice, intent.language.states.isEmpty, intent.language.text.wholeMatch(of: /(?:这台(?:设备|电脑)?|本机|this (?:mac|device|computer))/) != nil {
            return .caller
        }
        guard !intent.quoted || intent.language.text.isEmpty else { return nil }
        let fragment = intent.language.text.replacing(/^(?:(?:only|just)\s+|只看\s*)/, with: "")
        let answer = intent.clarifyingDevice ?? intent.originCorrection ?? intent.topicClarification ??
            HomeOverviewQuery.key(intent.subject.label ?? fragment)
        guard !answer.isEmpty else { return nil }
        let matches = app.devices.filter { homeOverviewDeviceName($0.id).map(HomeOverviewQuery.key) == answer }
        guard matches.count == 1, let chosen = matches.first, (try? requirePairedDevice(caller)) != nil,
              (try? requirePairedDevice(chosen.id)) != nil else { return nil }
        return .named(answer)
    }

    /// Re-resolve an explicit source refinement on every page. The saved
    /// input is an index into a private turn, never a cached device grant.
    func referringToHomeOrigin(_ intent: HomeListIntent, query: HomeOverviewQuery) -> Bool {
        let phrase = intent.language
        let deviceSubject = query.deviceRole == nil && query.countOnly && !phrase.states.isEmpty &&
            phrase.words.contains("did") && !phrase.words.isDisjoint(with: ["start", "put", "queue", "enqueue", "send"])
        guard !intent.quoted, !intent.groupsByOrigin, !phrase.allDevices,
              !phrase.continuation, !HomeReplyHistory.freshTopic(phrase.text),
              phrase.refersToList || !phrase.workspace || deviceSubject,
              phrase.refersToList || query.countOnly || phrase.words.contains("ones") || phrase.words.contains("one") ||
                phrase.words.contains("list") || phrase.words.contains("origin") ||
                (query.deviceRole == .origin && phrase.words.contains("which")) else { return false }
        if intent.originClause.name != nil || phrase.words.contains("device") || intent.localDevice { return true }
        let line = " " + HomeOverviewQuery.key(phrase.text) + " "
        return app.devices.contains { row in
            guard let name = homeOverviewDeviceName(row.id) else { return false }
            let alias = HomeOverviewQuery.key(name)
            return !alias.isEmpty && line.contains(" " + alias + " ")
        }
    }

    private static let homeOriginSyntax = (HomeOverviewQuery.chineseGrammar +
        ["其中", "清单", "列表", "里", "这组", "那组", "那些", "这些", "是不是", "刚才", "仅看"]).sorted { $0.count > $1.count }

    func narrowingHomeSearch(_ prior: HomeOverviewQuery, by text: String, device: UUID,
                             answer: HomeOverviewQuery.Participant? = nil, parsed: HomeTurnIntent? = nil) -> HomeOverviewQuery? {
        guard prior.focus == .progress, prior.deviceRole != .execution else { return nil }
        let turn = parsed ?? homeTurn(text, initial: false)
        var source = turn.query
        let intent = turn.request
        guard !intent.originClause.blocked else { return nil }
        let update = answer != nil && intent.deviceAnswerOnly ? HomeScopeUpdate.replaceOrigin : turn.update
        if update == .removeOrigin { return turn.removingOrigin(from: prior) }
        guard source.assignedTarget == nil || source.assignedTarget == prior.assignedTarget else { return nil }
        if let answer { source.participant = answer }
        else if let name = intent.sourceArgument { source.participant = .named(name) }
        else if intent.localDevice { source.participant = .caller }
        else if let label = intent.originCorrection, intent.clarifyingDevice == nil, source.resolveDevice(in: self, caller: device) == nil {
            source.participant = .named(label)
        } else if prior.exact, source.resolveDevice(in: self, caller: device) == nil,
                let label = intent.clarifyingDevice {
            source.participant = .named(label)
            guard source.resolveDevice(in: self, caller: device) != nil else { return nil }
        }
        if source.resolveDevice(in: self, caller: device) == nil {
            let phrase = intent.language.checksReplies ? intent.language.replyPopulation.text : HomeWorkspaceLanguage.subject(text).body.lowercased()
            let matches = app.devices.compactMap { row -> String? in
                guard let name = homeOverviewDeviceName(row.id), !name.isEmpty,
                      let range = phrase.range(of: name.lowercased()) else { return nil }
                // A known short alias cannot stand in for a longer
                // unknown alias, e.g. "Studio" inside "Studio West".
                var rest = phrase.replacingCharacters(in: range, with: " ")
                // A qualifier in another script is still part of the
                // selector. Only discard actual query grammar.
                if rest.contains(where: { !$0.isASCII }) {
                    for token in Self.homeOriginSyntax {
                        rest = rest.replacingOccurrences(of: token, with: " ")
                    }
                }
                let words = rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let syntax = HomeWorkspaceLanguage.scopeTokens.union(HomeOverviewQuery.grammar).union([
                    "mean", "meant", "m", "asking", "two", "within", "among", "them", "entry", "group", "launch", "initiate",
                    "raised", "requested", "originated", "start", "whose", "specifically", "subset", "filter",
                    "narrow", "create", "we", "entries", "originally", "belong", "submissions", "mac", "put", "enqueue"])
                guard words.allSatisfy({ syntax.contains(String($0)) }) else { return nil }
                return name
            }
            guard matches.count == 1, let label = matches.first else { return nil }
            source.participant = .named(HomeOverviewQuery.key(label))
        }
        guard let id = source.resolveDevice(in: self, caller: device), let participant = source.participant,
              prior.deviceRole != .origin || prior.resolveDevice(in: self, caller: device) == id ||
                update == .replaceOrigin,
              var result = HomeMissingDevice(role: .origin, base: prior).choosing(participant, in: self, caller: device)
        else { return nil }
        // A device refinement can carry an independent state constraint.
        // Never report the full device count for the narrowed question.
        let states = source.replyCheck ? intent.replyStates : intent.language.states
        if !intent.allStates && !states.isEmpty {
            guard let filtered = result.filtering(by: states) else { return nil }
            result = filtered
        }
        result.recent = result.recent || source.recent
        result.countOnly = source.countOnly && !source.replyCheck
        result.replyCheck = source.replyCheck
        return result
    }

    func originalHomeSearch(_ cursor: HomeOverviewCursor, in conversation: HomeAgentConversation, device: UUID) -> HomeOverviewQuery? {
        guard conversation.turns.indices.contains(cursor.search) else { return nil }
        let initial = homeTurn(conversation.turns[cursor.search].question, initial: cursor.search == 0)
        var base = initial.query
        if cursor.search == 0, let parts = initial.subtraction {
            // The current exclusion is the verified restriction below. A
            // release must not reapply it or make it a positive selector.
            guard cursor.restrictions != nil, let original = HomeTurnIntent.exclusionBase(parts.subject) else { return nil }
            base = original
        }
        guard base.focus == .review || base.focus == .progress || (base.conflictingDeviceRoles && cursor.originFilter != nil) else { return nil }
        guard let restrictions = cursor.restrictions else {
            // A legacy cursor with successive amendments might have lost
            // a filter. A new explicit search is needed to disambiguate it.
            guard cursor.targetFilter == nil, cursor.originFilter == nil, cursor.statusFilter == nil, base.deviceRole == nil else { return nil }
            return base
        }
        // Replay independent edits in their original order. Removing an
        // origin after changing the state must not require the device to
        // still be selected at the end of the replay.
        func field(_ text: String) -> HomeListAmendment? {
            HomeRouteUpdate(text, in: self)?.field ?? HomeListAmendment(text, in: self)
        }
        let statusFirst = (cursor.statusFilter ?? .max) < (cursor.originFilter ?? .min)
        func applyStatus() -> Bool {
            guard let index = cursor.statusFilter else { return true }
            guard conversation.turns.indices.contains(index) else { return false }
            let text = conversation.turns[index].question
            if let edit = field(text), edit.role == nil {
                guard let changed = edit.applying(to: base, in: self, caller: device, restoring: restrictions) else { return false }
                base = changed
                return true
            }
            if let status = HomeTurnIntent.deviceModifier(text)?.status {
                guard !base.exact, !base.retryAdvice else { return false }
                base.statuses = [status]
                return true
            }
            let request = HomeListIntent(text)
            if case .status(let states) = request.filterDirective {
                guard !base.exact, !base.retryAdvice else { return false }
                base.statuses = states
                return true
            }
            guard let replacement = request.sameOriginStatus else { return true }
            guard !base.exact, base.deviceRole == .origin || (statusFirst && base.deviceRole == nil) else { return false }
            base.statuses = [replacement]
            return true
        }
        if statusFirst && !applyStatus() { return nil }
        if let index = cursor.originFilter {
            guard conversation.turns.indices.contains(index) else { return nil }
            let amendment = conversation.turns[index].question
            let turn = homeTurn(amendment, initial: false)
            var answer = homeDeviceAnswer(turn.request, caller: device, resolvingRole: true)
            if turn.updatesTarget(), let id = turn.request.assignedTarget, let name = homeOverviewDeviceName(id) {
                answer = .named(HomeOverviewQuery.key(name))
            }
            if let edit = field(amendment) {
                guard edit.role == .origin, let changed = edit.applying(to: base, in: self, caller: device, restoring: restrictions)
                else { return nil }
                base = changed
            } else if turn.releasedRole != nil {
                guard let amended = turn.editing(.origin, of: base, in: self, caller: device) else { return nil }
                base = amended
            } else if let answer, turn.request.topicClarification != nil || turn.request.deviceOperand(in: self) != nil {
                guard let amended = HomeMissingDevice(role: .origin, base: base).choosing(answer, in: self, caller: device)
                else { return nil }
                base = amended
            } else if let supplied = answer, let slot = homeMissingDevice(in: initial, caller: device),
                      let amended = slot.applying(supplied, reply: turn, in: self, caller: device) {
                base = amended
            } else if let answer, base.deviceRole == .target,
                      let amended = HomeMissingDevice(role: .origin, base: base).applying(answer, reply: turn, in: self, caller: device) {
                base = amended
            } else if let amended = narrowingHomeSearch(base, by: amendment, device: device,
                                                         answer: answer, parsed: turn) {
                base = amended
            } else { return nil }
        }
        if !statusFirst && !applyStatus() { return nil }
        if let index = cursor.targetFilter {
            guard conversation.turns.indices.contains(index) else { return nil }
            let update = homeTurn(conversation.turns[index].question, initial: false)
            let answer = homeDeviceAnswer(update.request, caller: device, resolvingRole: true)
            if let edit = field(conversation.turns[index].question) {
                guard edit.role == .target, let changed = edit.applying(to: base, in: self, caller: device, restoring: restrictions)
                else { return nil }
                base = changed
            } else if update.releasedRole != nil {
                guard let amended = update.editing(.target, of: base, in: self, caller: device) else { return nil }
                base = amended
            } else if update.request.deviceOperand(in: self) != nil || update.request.topicClarification != nil ||
                        (base.assignedTarget != nil && update.request.bareDeviceAnswer(answer)) {
                guard let answer,
                      let amended = HomeMissingDevice(role: .target, base: base).choosing(answer, in: self, caller: device)
                else { return nil }
                base = amended
            } else if let amended = update.addingTarget(to: base) {
                base = amended
            } else {
                guard let answer,
                      let amended = HomeMissingDevice(role: .target, base: base).applying(answer, reply: update, in: self, caller: device)
                else { return nil }
                base = amended
            }
        }
        guard base.assignedTarget == restrictions.assignedTarget else { return nil }
        if let assigned = base.assignedTarget, (try? requirePairedDevice(assigned)) == nil { return nil }
        let states = Set(restrictions.states)
        guard base.statuses.isEmpty || !states.isEmpty && states.isSubset(of: base.statuses),
              !base.recent || restrictions.recent, base.deviceRole == restrictions.role else { return nil }
        if let selected = restrictions.device {
            guard base.deviceRole != nil, base.resolveDevice(in: self, caller: device) == selected,
                  (try? requirePairedDevice(selected)) != nil else { return nil }
        } else if base.deviceRole != nil { return nil }
        switch restrictions.exclusion {
        case .origin(let id), .target(let id):
            guard (try? requirePairedDevice(id)) != nil else { return nil }
        default: break
        }
        base.exclusion = restrictions.exclusion
        base.statuses = states
        base.recent = restrictions.recent
        return base
    }
}

extension HomeListIntent {
    /// Apply state constraints to the population, not to the answer
    /// noun ("completed responses") or a separate question about delivery.
    /// A generic quantifier by itself cannot turn another subject
    /// (e.g. projects or customers) into the previous task list.
    var unresolvedPopulation: Bool {
        guard language.checksReplies, !language.waitingForReply, !language.exceptionsOnly else { return false }
        // A quantifier cannot acquire a noun from the next sentence.
        // Requests to explain an external receipt have their own subject.
        let predicate = HomeWorkspaceLanguage(firstClause).replyPopulation.text
        let tokens = predicate.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let known = HomeOverviewQuery.grammar.union(HomeWorkspaceLanguage.scopeTokens).union([
            "entries", "entry", "set", "group", "batch", "those", "them", "each", "above", "previous",
            "earlier", "original", "selection", "everyone", "collection", "everybody", "anything",
            "something", "everything", "single", "already", "there", "yet", "only", "now"])
        var quantified = false
        for token in tokens {
            if ["all", "every", "each", "both", "those", "these"].contains(token) {
                quantified = true
            } else if quantified {
                if !known.contains(token) { return true }
                if !["of", "the", "single", "our", "my", "your", "their"].contains(token) { quantified = false }
            }
        }
        return false
    }

    /// A closed question about a real side effect requires a receipt.
    /// Keep requests for an explanation, definition or draft separate.
    var verifiesExternalOutcome: Bool {
        let text = language.text
        if asksWithoutSources || isDefinition { return false }
        let check = text.contains(/^(?:please\s+)?(?:did|was|were|have|has|is|are|check|verify|confirm|(?:can|could|would) you (?:check|confirm|verify))\b/) ||
            text.contains(/是否|有没|确认|核实|办[好妥]|了[吗没么]|了没有|没有$/)
        guard !language.replyPredicate, !explainsProcess, !independentReason,
              !(singleReference && language.text.contains(/(?:开始|着手|正在|还在|已经在)(?:做|处理|工作|运行)|(?:做|处理|运行)完了/) && !asksForExternalProof),
              !text.contains(/^(?:how|why|what is|what are)\b|怎么|为什么|如何|是什么/),
              !text.contains(/(?:正在|还在|仍在|在)执行(?:中|着)?$/) else { return false }
        // A verification can refer to an entire prior list. The referent
        // cannot itself prove execution, even if every task has replied.
        let outcome = text.contains(/(?:办|做|发|交|通过)(?:没(?:有)?|了)(?:吗|没有|没|么)|实际(?:办|做|发|交|通过)/) ||
            text.contains(/\b(?:execute[d]?|deliver(?:ed)?|go through|went through|(?:take|took|taken) effect|(?:put )?in(?:to)? effect|carried out|processed|get sent|gone through)\b/) ||
            text.contains(/生效|交付|执行|落实|办成|办到|办好|办完|送达|到[账帐]|(?:结果|操作|变更|改动)(?:真的|实际)?落地|(?:付|交|发|送)(?:出|上|到)(?:来|去)?了/) ||
            text.contains(/\b(?:this|that|it|these|those|they)\b.*\b(?:happen(?:ed)?|reached|arrived)\b/)
        // A requested verification of a third-party result cannot
        // come from generation history. A proposed handoff with a
        // recipient likewise cannot be promised by a task status.
        let recipient = text.contains(/\breceive(?:d)?\b|收到|(?:发|送|寄|递|交|转)(?:给|至)[^，。？！]+/)
        if (check || endsInQuestion) && recipient && !language.workspace { return true }
        guard check || outcome && (endsInQuestion || text.contains(/了没|了吗|了么/)) else { return false }
        if outcome && !language.workspace { return true }
        return asksForExternalProof ||
            text.contains(/\b(?:sent|send|submit|submitted|deliver|book|booked|paid|pay|applied|published|shipped|go through|went through)\b/) ||
            text.contains(/发送|发出|发了|订[上好]|送到|寄出|提交|发布|付款|支付|到账|收到|预订|下单/) ||
            text.contains(/(?:发|送|递|交|寄|转)(?:给|到|至)[^，。？！]{1,28}(?:了|没|了吗|没有|了么)$/)
    }

    /// Some follow-ups ask for real-world confirmation without naming
    /// an operation. Only use this in a live task conversation, not as
    /// a free-standing text or general knowledge classifier.
    var requiresIndependentProof: Bool {
        guard !quoted, !language.replyPredicate, !language.workspace, !asksAboutStart,
              !language.refersToList, language.states.isEmpty, !independentReason,
              !language.text.contains(/^(?:how|why|what|which)\b|怎么|如何|为什么|原理/) else { return false }
        let text = language.text
        let confirmation = text.contains(/\b(?:really|actually|in fact)\b|实际|真的|确实/)
        let check = text.contains(/^(?:did|have|has|was|were|is|are|do (?:we|you) know|can (?:you|we) (?:confirm|verify))\b|确认|核实|是否|有没有|了[么吗没]/)
        return check && confirmation && (endsInQuestion || text.contains(/(?:了没|了吗|是否)/))
    }

    var asksForExternalProof: Bool {
        let words = language.words
        let confirmation = !words.isDisjoint(with: ["actually", "really", "proof", "prove", "external", "outside", "confirm"]) ||
            has("实际", "真的", "证明", "确认", "外部")
        return has("executed", "delivered", "办妥", "执行成功", "执行过", "送达", "办完", "办结", "外部操作") ||
            confirmation && (!words.isDisjoint(with: ["done", "complete", "completed", "finished", "delivery", "execution", "run", "performed",
                                                      "payment", "purchase", "booking", "transaction"]) ||
                             has("执行", "完成", "做完", "送出"))
    }

    var replyStates: Set<WorkStatus> { replyClause.states }

    var firstClause: String { String(language.text.prefix { !"?!.;。！？；".contains($0) }) }

    var replyClause: HomeWorkspaceLanguage {
        let predicate = firstClause.replacingOccurrences(
            of: #"\b(?:completed|finished|done)\s+(?:responses?|repl(?:y|ies)|answers?|actions?)\b|(?:完成|结束)(?:了|的)?(?:回复|答复|回答)"#,
            with: " ", options: .regularExpression)
        return HomeWorkspaceLanguage(predicate)
    }

    /// Reusing an earlier group is permitted only if this clause can
    /// be accounted for in full. Never lose a project or a name while
    /// converting the state predicate to a filter on a saved search.
    var closedStateClause: Bool {
        // The implicit verb branch of statusFollowUp already consumes
        // the entire sentence. It never returns a partial parse.
        if language.states.isEmpty { return true }
        var rest = language.text
        if rest.contains(where: { !$0.isASCII }) {
            for token in ["刚才", "上述", "其中", "这批", "那批", "这组", "那组", "这些", "那些", "它们", "上一份", "上面", "清单", "列表", "里面", "里", "中", "谁", "那"] + HomeOverviewQuery.chineseGrammar {
                rest = rest.replacingOccurrences(of: token, with: " ")
            }
        }
        let syntax = HomeWorkspaceLanguage.scopeTokens.union(HomeOverviewQuery.grammar).union(
            ["them", "those", "that", "these", "above", "previous", "group", "set", "among", "only", "earlier"])
        return rest.split { !$0.isLetter && !$0.isNumber }.allSatisfy { syntax.contains(String($0)) }
    }

    /// "Only" limits an established list even when the task noun is
    /// repeated. An explicit workspace or an unparsed name is not an
    /// implicit reference to that list.
    var restrictsList: Bool {
        !quoted && !subject.ambiguous && !wholeWorkspace && !language.unsupportedFilter &&
            !language.negatesStatus && !language.inclusiveScope &&
            !language.words.contains("workspace") && !language.text.contains("工作区") &&
            language.text.contains(/^(?:only\b|只看)/) && Self.containsOnlyPredicates(language.text)
    }

    /// Only a closed, subject-free predicate can modify the saved list.
    /// A title, a different subject or a change of topic takes its own path.
    var statusFollowUp: WorkStatus? {
        guard !quoted, !language.checksReplies, !language.asksAboutRetry,
              !HomeReplyHistory.freshTopic(language.text), HomeWriting(question: language.text) == .none,
              !language.unsupportedFilter, !independentScenario, !language.continuation else { return nil }
        let words = language.words
        let requested = language.states
        if requested.count == 1 && (language.refersToList || restrictsList) &&
            !language.inclusiveScope && !language.refersToObject {
            return requested.first
        }
        if !words.isDisjoint(with: ["ones", "those", "them"]) && requested.count == 1 &&
            !language.workspace && !language.wantsComparison {
            return requested.first
        }
        // Omitted Chinese subjects commonly use an aspect marker and
        // verb. Do not interpret “not finished” as “running”: queued and
        // interrupted tasks also lack a finished reply.
        guard !language.workspace, !language.refersToObject,
              language.text.contains(where: { !$0.isASCII }),
              let action = language.text.range(of: #"(?:正在|还在|仍在|在)(?:执行|运行|处理|进行|干活|做|跑)|运行中?|进行中|在跑"#,
                                                options: .regularExpression) else { return nil }
        let residual = language.text.replacingCharacters(in: action, with: "")
            .replacingOccurrences(of: #"(?:其中|现在|目前|当前|哪(?:几|一)?[些个项条件]|几[个项条件]|多少|谁|什么|一[下个项]|是|有|着|那|还|仍|的|请|列|看|呢|吗|[，, ])"#,
                                  with: "", options: .regularExpression)
        return residual.isEmpty ? .running : nil
    }

    var unresolvedProgress: Bool {
        guard !quoted, !independentScenario, !HomeReplyHistory.freshTopic(language.text),
              HomeWriting(question: language.text) == .none else { return false }
        return has("还在", "仍在", "正在", "在执行", "还没", "刚才那", "执行过", "已经执行", "送达", "delivered", "actually run", "executed") ||
            (!language.words.isDisjoint(with: ["count", "many", "which"]) &&
             (!language.words.isDisjoint(with: ["ones", "list", "entries"]) || has("of these", "of those", "of them")))
    }
}

extension HomeOverviewQuery {
    func filtering(by requested: Set<WorkStatus>) -> HomeOverviewQuery? {
        guard focus == .progress else { return nil }
        let common = statuses.isEmpty ? requested : statuses.intersection(requested)
        guard !common.isEmpty else { return nil }
        var selection = self
        selection.statuses = common
        return selection
    }
}

/// Coverage is a question about an authorized population. A reply is
/// evidence of generation only. A request for proof of execution cannot
/// be satisfied by testing for a message or by asking the language model.
enum HomeCoverageIntent {
    case replies, exceptions, receipt, clarify

    /// A named drill-down does not change the subject of a later
    /// question which explicitly asks about the original population.
    static func hasGroupSubject(_ language: HomeWorkspaceLanguage) -> Bool {
        !language.words.isDisjoint(with: ["group", "set", "batch", "collection", "selection", "everyone", "everything", "entries"]) ||
            ["整批", "全部", "所有", "都", "每个", "每件", "每项", "每条", "清单", "列表", "各项", "那组", "这组"].contains(where: language.text.contains)
    }

    static func resolve(_ intent: HomeListIntent, query: HomeOverviewQuery,
                        cursor: HomeOverviewCursor?) -> Self? {
        let language = intent.language
        let t = language.text
        guard !intent.quoted, !HomeReplyHistory.freshTopic(t), !language.waitingForUser,
              HomeWriting(question: t) == .none, !query.retryAdvice, query.focus != .change,
              query.positions.isEmpty, query.absolutePosition == nil, !query.currentPage,
              !language.continuation, !intent.groupsByOrigin else { return nil }
        func contains(_ strings: String...) -> Bool { strings.contains { t.contains($0) } }
        func any(_ tokens: String...) -> Bool { !language.words.isDisjoint(with: tokens) }
        let priorInventory = intent.earlierPopulation
        let group = language.priorReplyGroup || priorInventory || (cursor != nil && contains("the tasks ", "the jobs ")) ||
            hasGroupSubject(language)
        let plural = group || any("each", "all", "every", "they", "them", "ones", "any") ||
            contains("几项", "哪些", "还有", "有没有", "是否全")
        let response = language.replyPredicate
        let proof = intent.asksForExternalProof || intent.verifiesExternalOutcome
        // Separate an inference about the meaning of a reply from a
        // second question following a request for the actual counts.
        let first = intent.firstClause
        if response && (cursor != nil || language.workspace) &&
            ["count as", "prove", "mean ", "意味着", "能证明", "是否等同", "是否就算"].contains(where: first.contains) &&
            ["action", "delivery", "execut", "sent", "delivered", "done", "external", "completed", "操作", "已经完成", "送达", "执行"].contains(where: first.contains) {
            return .receipt
        }
        let gap = language.exceptionsOnly || any("exception", "exceptions", "missing", "gaps", "outliers", "lacking", "without") ||
            contains("例外", "缺", "遗漏", "漏回", "没有", "没收到", "没回", "还没", "未回", "未答", "n't", "n’t", "nothing back")
        let request = any("just", "only", "list", "show", "give", "which", "where", "any", "who", "filter") ||
            contains("只", "列", "哪", "有没", "给我", "单独")
        let narrow = request && !response && gap &&
            (language.priorReplyGroup || language.exceptionsOnly ||
             ((cursor?.exceptions == true || any("exceptions", "outliers", "gaps") || contains("例外")) && language.omittedReplySubject))
        guard language.exceptionsOnly || narrow || (response && (plural || language.waitingForReply)) ||
            (proof && cursor != nil && (group || !language.workspace)) else { return nil }

        // “Are unanswered tasks running?” asks for the inverse of
        // response coverage within a status. Do not swap the predicates.
        if response && !intent.replyStates.isEmpty &&
            t.range(of: #"\b(?:without (?:an? )?(?:reply|answer|response)|unanswered|no (?:reply|answer|response))\b[^?.!]*\b(?:running|in progress|queued|failed|finished|completed)\b|(?:未|没有|没)(?:回复|答复|回答)[^，。？！]*(?:运行|进行中|排队|失败|完成)"#,
                    options: .regularExpression) != nil { return .clarify }

        // A new explicit search must go through normal status, source,
        // title and time resolution. Do not erase qualifiers to reuse a list.
        guard cursor != nil else {
            if language.exceptionsOnly || narrow || language.priorReplyGroup || priorInventory { return .clarify }
            return nil
        }
        if intent.independentInventory { return nil }
        if intent.singleReference && !group || query.distribution || query.relation != nil ||
            query.deviceRole == .execution || query.deviceRole == .target || intent.localDevice ||
            intent.originVerb { return nil }
        if query.recent || intent.replyClause.negatesStatus || intent.unresolvedPopulation ||
            any("project", "projects", "area", "areas", "yesterday", "today", "since", "between", "except", "excluding", "named", "titled") ||
            contains("项目", "领域", "昨天", "今天", "最近", "排除", "除了", "名为", "标题") { return .clarify }
        if query.deviceRole == .origin || t.contains("from ") {
            // “From” may qualify the answer's author or previous list.
            // No other unidentified source is safe to drop.
            let residual = t.replacingOccurrences(
                of: #"\bfrom\s+(?:(?:the|this|that|last|original|earlier|prior|previous|your|our|an?)\s+)*(?:assistant|list|set|group|selection|batch)\b"#,
                with: "", options: .regularExpression)
            if residual.contains("from ") { return nil }
        }
        if language.exceptionsOnly || narrow {
            return cursor?.exceptions == true ? .exceptions : .clarify
        }
        if proof && !response { return .receipt }
        // An explicit workspace or independent population replaces the
        // earlier list. Without an object, a plural follow-up refers to
        // the selected scope, never the last displayed row.
        if language.workspace && (!group || any("workspace") || contains("工作区")) { return nil }
        guard intent.replyStates.count <= 1 else { return .clarify }
        return .replies
    }
}
