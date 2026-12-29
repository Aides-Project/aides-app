import AidesCore
import Foundation

extension HomeListIntent {
    static var subsetCue: Regex<Substring> { /其中|之中|里面|\b(?:within|among|of those|of them)\b/ }

    // No replacement name, no role. A correction to a two-ended
    // query can ask for the missing input but cannot select either end.
    var unspecifiedDeviceChange: Bool {
        guard !quoted, !subject.ambiguous, !language.workspace, language.states.isEmpty,
              !originVerb, !containsTargetRestriction, !language.unsupportedFilter,
              !language.text.contains(/\b(?:origin|source|not|never|don['’]t)\b|来源|不|别/) else { return false }
        return language.text.contains(/\bdevice filters?\b|设备(?:条件|限制|筛选)/) &&
            language.text.contains(/\b(?:change|switch)\b|改|换/)
    }

    var subsetRequest: Bool {
        language.refersToList || earlierPopulation || restrictsList || language.text.contains(Self.subsetCue)
    }
}

/// What part of the previous search, if any, the user is changing.
/// Only a subset or a page can reuse the previous membership proof.
/// Changing the source starts a fresh authorized scan of that search.
enum HomeScopeUpdate {
    case keep, subset, replaceOrigin, replaceTarget, removeOrigin, removeTarget, clarifyDevice, independent

    init(_ intent: HomeListIntent, query: HomeOverviewQuery) {
        let workspace = intent.language.words.contains("workspace") || intent.language.text.contains("工作区")
        if !intent.quoted && intent.combinesDevices && !workspace {
            self = .removeOrigin
        } else if intent.quoted || intent.wholeWorkspace {
            self = .independent
        } else if intent.subsetRequest {
            self = .subset
        } else if intent.changedDevice == .target {
            self = .replaceTarget
        } else if intent.sourceArgument != nil || intent.originCorrection != nil || intent.localDevice ||
                    query.deviceRole == .origin && intent.language.text.contains(/换|改为|改成|\binstead\b/) {
            self = .replaceOrigin
        } else if intent.amendsOrigin || intent.supplementsName || intent.statusFollowUp != nil ||
                    query.deviceRole != nil && !intent.language.workspace {
            self = .subset
        } else if query.focus == .more || query.focus == .detail || intent.language.exceptionsOnly {
            self = .keep
        } else {
            self = .independent
        }
    }
}

/// Bind the request to a subject and an operation once per host lookup.
/// This deliberately has no task records. It cannot grant authority, and
/// a new call at commit time must construct it again from live state.
struct HomeTurnIntent {
    enum Target { case independent, single, page, population, unresolved }
    enum Operation { case explanation, progress, draft, receipt, replies }
    let request: HomeListIntent
    private(set) var query: HomeOverviewQuery
    private(set) var update: HomeScopeUpdate
    private(set) var target: Target
    private(set) var operation: Operation
    let writing: HomeWriting
    let releasedRole: HomeOverviewQuery.DeviceRole?
    let preservedRole: HomeOverviewQuery.DeviceRole?
    let pairedStatus: WorkStatus?
    // Only a previously named, revalidated reference may bridge a
    // clarification. A row count is never a source identity.
    private(set) var replySelection: Int?

    init(_ text: String, initial: Bool, devices: [(id: UUID, name: String)] = []) {
        let modifier = Self.deviceModifier(text)
        preservedRole = modifier?.role
        pairedStatus = modifier?.status
        let change = modifier?.rest ?? text
        let edit = Self.releaseClause(change)
        releasedRole = edit?.role
        let body = edit?.rest ?? change
        let intent = HomeListIntent(body, devices: devices)
        request = intent
        var selection = HomeOverviewQuery(body, initial: initial, parsed: intent)
        if edit != nil && releasedRole == nil { selection.focus = .choose }
        let reply = intent.singleReplyInquiry && !HomeCoverageIntent.hasGroupSubject(intent.language)
        if reply {
            selection.focus = .detail
            selection.replyCheck = false
        }
        query = selection
        update = HomeScopeUpdate(intent, query: selection)
        let tokens = intent.language
        let referring = intent.earlierPopulation || tokens.refersToList || tokens.priorReplyGroup
        writing = HomeWriting(question: intent.subject.body)
        if let releasedRole {
            target = .population
            operation = .progress
            update = releasedRole == .origin ? .removeOrigin : .removeTarget
            return
        }
        if intent.asksWithoutSources || intent.isDefinition || intent.explainsProcess ||
            (intent.independentReason && tokens.text.contains(/为什么|^why\s/)) {
            operation = .explanation
            target = .independent
            return
        }
        if reply {
            operation = .replies
            target = .single
            return
        }
        if intent.subject.ambiguous { target = .unresolved }
        else if selection.currentPage || selection.positionPage != nil { target = .page }
        else if intent.quoted || selection.absolutePosition != nil || !selection.positions.isEmpty {
            target = .single
        } else if intent.wholeWorkspace || selection.countOnly && tokens.asksForTotal ||
                    referring && !intent.singleReference || tokens.exceptionsOnly || selection.focus == .more {
            target = .population
        } else if intent.singleReference || intent.currentObjectProgress { target = .single }
        else if selection.focus == .choose { target = .unresolved }
        else { target = .independent }

        if writing != .none { operation = .draft }
        else if selection.replyCheck || tokens.checksReplies { operation = .replies }
        else if intent.verifiesExternalOutcome { operation = .receipt }
        else { operation = .progress }
    }

    /// An unfinished device query has no wider list to page, count or
    /// select from. An independently specified search can replace it.
    var continuesPendingLookup: Bool {
        let language = request.language
        if request.deviceFragment(whileWaiting: true) || language.exceptionsOnly ||
            language.continuation || language.countOfSelection && !language.workspace { return true }
        guard operation == .progress, !request.quoted, !request.wholeWorkspace,
              query.deviceRole == nil, language.states.isEmpty else { return false }
        return request.earlierPopulation || language.refersToList ||
            (language.workspace && language.words.isSuperset(of: ["which", "of"]))
    }

    /// A single selection can supply an omitted subject, never a missing
    /// receipt. Reuse the ordinary detail lookup to revalidate its pins.
    func resolvingFollowUp(in conversation: HomeAgentConversation, question: String,
                           prior: HomeAgentLedger.Conversation?) -> Self {
        guard writing == .none, releasedRole == nil else { return self }
        if operation == .explanation, request.asksWithoutSources || request.isDefinition { return self }
        var turn = self
        let latest = conversation.turns.last
        let count = max(latest?.tasks?.count ?? 0, latest?.itemVersions?.count ?? 0)
        let selected = conversation.itemVersion != nil || count == 1
        if HomeReplyHistory.freshTopic(question) {
            if selected, query.focus == .general {
                turn.operation = .explanation
                turn.target = .independent
                turn.update = .independent
            }
            return turn
        }
        let language = request.language
        let ordinary = (prior?.generalTail ?? 0) > 0 || prior?.generalIndices?.isEmpty == false
        let cursor = ordinary ? nil : prior?.overviewCursor
        if operation == .progress, cursor?.restrictions?.role == .origin,
           cursor?.restrictions?.assignedTarget != nil, request.unspecifiedDeviceChange {
            turn.update = .clarifyDevice
            turn.target = .unresolved
            turn.query.focus = .choose
            return turn
        }
        let previous = conversation.turns.dropLast().last
        let hasContext = selected || count > 0 || cursor != nil ||
            (!ordinary && (previous?.tasks?.isEmpty == false || previous?.itemVersions?.isEmpty == false))
        // A source question refers to the last check, not necessarily the
        // last row. A failed delivery check deliberately has no task row.
        if hasContext, !ordinary, operation != .explanation, !request.quoted, !request.subject.ambiguous,
           query.focus != .change, !request.containsTargetRestriction, query.deviceRole == nil {
            let source = prior?.lastWasDraft != true && request.asksForCurrentSource
            let checked = source ? latest.map { HomeListIntent($0.question) } : nil
            if request.checksArrival || checked?.checksExternalResult == true {
                turn.operation = .receipt
                turn.query.focus = .general
                turn.query.replyCheck = false
                return turn
            }
            if source, count == 1 {
                turn.operation = checked?.language.replyPredicate == true ? .replies : .progress
                turn.target = .single
                turn.update = .keep
                turn.query.focus = .detail
                turn.query.replyCheck = false
                return turn
            }
        }
        // Receipt guidance requires no access to the original task. A
        // missing task must not turn verification into free generation.
        if hasContext, operation != .explanation, query.focus == .general,
           !request.quoted, !request.containsTargetRestriction, query.deviceRole == nil,
           request.requiresIndependentProof || request.checksDeliveryEvidence {
            turn.operation = .receipt
            return turn
        }
        if !selected, count == 0, let cursor, cursor.shown == 1, !cursor.exceptions,
           conversation.turns.indices.contains(cursor.search), conversation.turns.indices.contains(cursor.page),
           let previous, previous.tasks?.count == 1,
           HomeWorkspaceLanguage.subject(conversation.turns[cursor.search].question).label != nil,
           request.checksSelectedReply {
            let anchor = conversation.turns[cursor.page]
            if cursor.page + 2 == conversation.turns.count {
                turn.replySelection = cursor.page
            } else if let latest, cursor.page + 2 < conversation.turns.count,
                      anchor.tasks == previous.tasks, anchor.itemVersions == previous.itemVersions,
                      anchor.updatedTaskIDs == nil, previous.updatedTaskIDs == nil {
                // A detail can repeat the same pin before a receipt gap.
                // Projected updates must not make two versions look equal.
                let check = HomeListIntent(latest.question)
                if !check.quoted && !check.subject.ambiguous && check.checksExternalResult {
                    turn.replySelection = cursor.page
                }
            }
        }
        guard selected || turn.replySelection != nil else { return self }
        guard !request.quoted, !request.subject.ambiguous, !request.originVerb, !request.localDevice,
              !request.originClause.blocked, request.originClause.name == nil, query.deviceRole == nil,
              !query.conflictingDeviceRoles, !request.containsTargetRestriction, query.relation == nil,
              !query.currentPage, query.positions.isEmpty, query.absolutePosition == nil,
              !request.wholeWorkspace, !request.earlierPopulation, !language.priorReplyGroup,
              !language.wantsComparison, !language.exceptionsOnly, query.focus != .change,
              !HomeCoverageIntent.hasGroupSubject(language) else { return self }
        if request.asksAboutCurrentTiming {
            turn.operation = .progress
        } else if operation == .explanation {
            return self
        } else if request.checksDeliveryEvidence {
            turn.operation = .receipt
        } else if request.checksSelectedReply {
            turn.operation = .replies
        } else if query.focus == .general, language.replyPredicate,
                  language.words.contains("assistant") || language.text.contains("助手") {
            // A qualifier the reply grammar cannot account for might name
            // someone else's task. Do not turn it into an ordinary prompt.
            turn.operation = .replies
            turn.target = .unresolved
            turn.query.focus = .choose
            return turn
        } else { return self }
        turn.target = .single
        turn.update = .keep
        turn.query.focus = turn.operation == .receipt ? .general : .detail
        turn.query.replyCheck = false
        return turn
    }
}

extension HomeListIntent {
    fileprivate var asksForCurrentSource: Bool {
        language.text.wholeMatch(of: /(?:what|where)(?:['’]s| is) (?:your|the) (?:source|proof|evidence)|(?:依据|出处|证据|来源)(?:在哪[里儿]?|是什么|呢)?/) != nil
    }

    fileprivate var checksExternalResult: Bool {
        checksArrival || verifiesExternalOutcome || checksDeliveryEvidence
    }

    fileprivate var checksArrival: Bool {
        let line = language.text
        guard !language.workspace, !independentScenario, !line.contains(/[:：]/) else { return false }
        // An assistant reply can be the premise of a question about a
        // different actor. Check the recipient and their action together.
        if line.contains(/\b(?:outcome|result)\b|结果/),
           line.contains(/\b(?:recipient|client|customer)\b|收件人|对方|客户/) { return true }
        if line.contains(/\b(?:recipient|client|customer)\s+(?:got|received|signed for)\b/) ||
            line.contains(/(?:收件人|对方|客户)[^，。？！,?!]{0,8}(?:[收拿]到|签收)|到了?(?:收件人|对方|客户)手[里中]/) { return true }
        return line.contains(/\b(?:did|has) (?:it|that|this) (?:get|got|arrive) there$/) ||
            line.contains(/\b(?:did|has) (?:the )?(?:recipient|client|customer) (?:get|got|receive[ds]?) (?:it|this|that)$/)
    }

    /// "Now" is the subject of the question, or qualifies a decision
    /// about the selected case. A time adverb alone is insufficient.
    fileprivate var asksAboutCurrentTiming: Bool {
        let line = language.text
        guard line.contains(/为什么|\bwhy\b/), line.contains(/\b(?:now|timing|urgent)\b|现在|此时|此刻|时机|紧急/) else { return false }
        return singleReference || line.contains(/^why (?:is )?(?:right )?now\b|为什么(?:偏偏|是|要|非得)*(?:现在|此时|此刻)$/) ||
            line.contains(/\b(?:it|this|attention|reminder|i (?:need|have) to)\b|提醒|处理|确认|决定|介入|需要我/)
    }

    var checksDeliveryEvidence: Bool {
        let line = language.text
        let proof = line.contains(/\b(?:proof|evidence|receipt|confirmation)\b|回执|凭证|证明|证据/)
        let result = line.contains(/\b(?:delivery|execution|recipient|received|sent)\b|交付|执行|对方|签收|收到/)
        return proof && (result || asksForExternalProof || line.contains(/\breceipt\b|回执/)) ||
            asksForExternalProof && !language.replyPredicate
    }

    /// Check only a closed reply predicate. Any outstanding noun can
    /// name another person, task or device and must not be discarded.
    fileprivate var checksSelectedReply: Bool {
        guard language.replyPredicate, !language.waitingForUser,
              !language.unsupportedFilter, !language.asksForTotal,
              language.words.isDisjoint(with: ["they", "all", "every", "each", "tasks", "jobs"]),
              !language.text.contains(/哪些|全部|每[个项条]|都/) else { return false }
        return closedReplyPredicate
    }

    /// A quotation can be the text to translate. An explicit request to
    /// leave the current item out of a general explanation also overrides
    /// an existing notification binding. Neither use needs prior evidence.
    var asksWithoutSources: Bool {
        let line = language.text
        if !subject.ambiguous, line.contains(/翻译|\btranslate\b/) {
            let parts = line.split(maxSplits: 1, whereSeparator: { ":：".contains($0) })
            if let head = parts.first, quoted || parts.count == 2,
               head.trimmingCharacters(in: .whitespaces).wholeMatch(of: /(?:please\s+)?translate(?:\s+(?:this|the following|this sentence))?(?:\s+(?:to|into)\s+[\p{L}-]+)?|(?:请|帮我|请帮我)?(?:把(?:这句话)?\s*)?翻译(?:一下|下)?(?:成\p{Han}{1,6})?/) != nil { return true }
        }
        // A complete, exclusive request can remain after a topic boundary
        // has removed the preceding "leave those tasks aside" clause.
        // Do not consume a qualifier such as "for this particular task".
        let general = line.contains(/\b(?:general(?:ly)?|standard|usual|typically)\b|一般|通用|常规|原理|原则|规则|通常/)
        guard general || line.contains(/\b(?:how|why|explain)\b|为什么|怎么|如何|解释/) else { return false }
        let clauses = line.split { ",，.。;；!?！？\n".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
        let ruleOnly = general && clauses.contains { part in
            part.wholeMatch(of: /(?:please )?(?:just|only) (?:explain )?(?:(?:the|a) )?(?:general|usual|standard) (?:rules?|principles?|process|explanation)/) != nil ||
            part.wholeMatch(of: /请?只(?:想|需要|要|需)?(?:讲|说|问|谈|了解|解释|说明)(?:一?下)?(?:一般|通用|常规)(?:性|的)?(?:原理|原则|规则|流程|做法|情况)/) != nil
        }
        if ruleOnly, clauses.count == 1, !quoted, !subject.ambiguous { return true }
        // Pair the exclusion with its object in the same clause. A
        // prohibition on acting ("don't approve") still permits checking
        // the actual case, as does asking why it ran without approval.
        return clauses.contains { text in
            let command = text.contains(/^(?:please )?(?:ignore|skip|disregard|exclude|(?:do not|don['’]t) (?:use|refer to|mention|discuss))\s+/) ||
                text.contains(/^(?:please )?(?:set|setting|leave|leaving|put|putting)\b.{1,48}\b(?:aside|out)\b|^(?:without (?:using|referring to|mentioning)|not about)\s+/) ||
                text.contains(/^(?:请|先|暂时|这次|我)*(?:忽略|撇开|抛开|排除|放下|(?:别|不(?:用|必|要|想)?)(?:看|管|提|问|谈|说|结合|考虑|针对|参考|引用|讨论|涉及))/)
            let contrast = general && text.contains(/\b(?:not (?:about )?(?:the|this|that|my)|without (?:using|referring to|mentioning))\b|^(?:我|而)?不是(?:问|说|指|[这那])|无关|放(?:在|到)?一边/)
            // A separate "only the general rule" gives a negated source
            // clause its scope even if its verb is unfamiliar.
            let negative = ruleOnly && text.contains(/^(?:(?:please |i )?(?:do not|don['’]t|without|not|no)\b|(?:请|我|先)*(?:不|别|勿))/)
            guard command || contrast || negative else { return false }
            let source = HomeWorkspaceLanguage(text)
            return source.workspace || source.refersToObject || source.refersToList ||
                text.contains(/\b(?:this|that|these|those|current|specific|previous|actual|item|reminder|notification|event|approval|case|example)\b|[这那]一?[个件项条]|当前|刚才|具体|提醒|日程|通知|例子/)
        }
    }

    /// Only a closed question about the assistant's answer is a
    /// single-task status check. Strip the predicate with the same
    /// parser as a batch reply query. Unknown qualifiers stay unbound.
    var singleReplyInquiry: Bool {
        guard !quoted, !subject.ambiguous, !originVerb, !language.waitingForUser,
              !language.refersToList, !language.priorReplyGroup, !language.exceptionsOnly,
              !language.wantsComparison, !language.unsupportedFilter,
              language.replyPredicate, !language.checksReplies,
              language.words.contains("assistant") || language.text.contains("助手"),
              HomeWriting(question: language.text) == .none else { return false }
        return closedReplyPredicate
    }

    private var closedReplyPredicate: Bool {
        let rest = language.replyPopulation.text
            .replacing(/\b(?:it|yet|already|now|responded|replied|answered)\b|(?:助手|你)?回了|这项|那项|没/, with: " ")
            .replacing(/\bcheck\s+(?:the|that)\s+[\p{L}\p{N}-]+\s+again\b/, with: " ")
        return Self.containsOnlyPredicates(rest)
    }

    /// A noun being defined names a concept, not a workspace task.
    var isDefinition: Bool {
        let line = language.text
        // Two quoted words in a definitional comparison are concepts,
        // not a request to open two named tasks. Do not generalize this
        // to a question about the status of a particular task.
        if subject.ambiguous && line.wholeMatch(of: /does\s+["“‘][\p{L} -]+["”’]\s+mean\s+["“‘][\p{L} -]+["”’]?/) != nil {
            return true
        }
        guard !subject.ambiguous, !language.refersToList, !language.refersToObject,
              !line.contains(/我的|工作区|刚才|为什么|\b(?:my|workspace|earlier|why)\b/) else { return false }
        if quoted {
            if line.wholeMatch(of: /(?:(?:please|could you|can you)\s+)?(?:explain|define|clarify)\s+(?:(?:the|this)\s+)?(?:term|word|phrase|concept)/) != nil { return true }
            return line.wholeMatch(of: /(?:what does|what is the meaning of)\s*(?:the (?:term|word|phrase))?\s*(?:mean)?/) != nil ||
                line.contains(/^(?:请|帮我)?(?:解释|说明)?\s*(?:一下)?\s*(?:这个|这|一)?(?:词|术语|词语|概念)?(?:的)?(?:意思|含义|是什么意思|是什么含义|指什么|(?:是)?(?:什么|啥)意思|怎么(?:解释|理解))$/)
        }
        // A role name can itself be the term being defined. Accept only
        // the complete term, not a task's device, an alias or an edit.
        if let term = line.wholeMatch(of: /什么是\s*(.+)/),
           Self.roleName(String(term.1)) != nil { return true }
        if let term = line.wholeMatch(of: /(?:what is an? (.+)|(?:please )?explain what an? (.+) means|what does an? (.+) mean)/),
           let concept = term.1 ?? term.2 ?? term.3,
           concept == "queue" || Self.roleName(String(concept)) != nil { return true }
        if !language.workspace, line.wholeMatch(of: /what is an? [\p{L}-]+(?: [\p{L}-]+){0,2}/) != nil,
           language.words.isDisjoint(with: ["i", "your", "our", "you", "it", "this", "that"]) { return true }
        if language.words.isDisjoint(with: ["it", "this", "that"]), line.wholeMatch(of: /what does [\p{L}-]+ mean/) != nil { return true }
        return line.wholeMatch(of: /(?:what does (?:the )?(?:term|word|phrase) [\p{L} -]+ mean|(?:please )?define (?:the )?(?:term|word|phrase) [\p{L} -]+)/) != nil ||
            line.wholeMatch(of: /[\p{Han}]{1,10}(?:这个|这|一)(?:词|概念|术语)(?:的)?(?:是什么意思|指什么|是什么含义)/) != nil
    }

    /// Discard only entire courtesy clauses, never an unrecognized
    /// restriction attached to a source or a project. Preserve punctuation
    /// within the body and the user's original question.
    static func scopedBody(_ input: String) -> String {
        guard input.contains(where: { ",，。;；?？!！—、".contains($0) }) else { return input }
        let clauses = input.split { ",，。;；?？!！—、".contains($0) }
        guard clauses.count > 1 else { return input }
        let remaining = clauses.filter { part in
            let clause = part.trimmingCharacters(in: .whitespaces)
            return clause.wholeMatch(of: /(?:(?:can|could|would) you )?(?:please )?(?:check|confirm|tell me|verify)(?: for me)?|please|thank(?:s| you)(?: very much)?|(?:请|麻烦|烦请)?(?:帮我)?(?:看|查|核对|确认)(?:一?下)?|谢谢(?:你)?|请问|麻烦了/) == nil
        }
        return remaining.isEmpty || remaining.count == clauses.count ? input : remaining.joined(separator: ", ")
    }

    /// Parse the governed noun, never an arbitrary substring of the user's
    /// question. "on" without an origin verb is not an originating device.
    var sourceArgument: String? {
        guard !originClause.blocked else { return nil }
        let text = language.text
        guard !language.unsupportedFilter, !groupsByOrigin, !language.allDevices, !language.negatesStatus,
              !text.contains(/\b(?:project|area|since|between|before|after|yesterday|tomorrow)\b|项目|领域|昨天|明天|以来/) else { return nil }
        if let name = originClause.name { return name }
        if let match = text.wholeMatch(of: /(?:only )?from (.+?) instead/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        // End the noun phrase at the governing predicate, not the end of
        // the sentence. Unparsed restrictions outside it still need to be
        // accounted for by the complete query, even for quoted titles.
        let source = text.firstMatch(of: /\b(?:i\s+)?(?:started|start|submitted|launched|created|initiated)\s+(?:on|from)\s+(?:my\s+)?/) ??
            text.firstMatch(of: /\bfrom\s+(?!(?:(?:the|this|that|my|your|our|last|previous|earlier)\s+)*(?:tasks?|jobs?|set|group|batch|list|assistant|workspace|chat|conversation)\b)(?:my\s+)?/)
        if let source {
            let tail = text[source.range.upperBound...]
            let boundary = tail.firstMatch(of: /\s+(?:am|is|are|was|were|have|has|had|do|does|did|received?|get|got|been|progressing|answered|which|that|who)\b|[,;.!?]/)
            let name = HomeOverviewQuery.key(String(tail[..<(boundary?.range.lowerBound ?? tail.endIndex)]))
            if !name.isEmpty { return name }
        }
        if let match = text.firstMatch(of: /(?:从|来自|由)\s*([^，,。、]+?)\s*上?\s*(?:发起|提交|创建)(?:的|[，,、]|$)/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        if let match = text.firstMatch(of: /(?:^|[，,、\s]|换成|改为|改成|那|从|由|来自)([^，,。、\s]+?)\s*上?\s*(?:发起|提交|创建)(?:的|[，,、]|$)/) {
            return HomeOverviewQuery.key(String(match.1))
        }
        return nil
    }

    /// An origin attached to a quantified task subject starts its own
    /// search. A phrase such as “among those” still refers to the old set.
    var explicitOriginGroup: Bool {
        guard !quoted, !groupsByOrigin, !language.unsupportedFilter,
              !language.text.contains(/\b(?:among|within|of those|of them|of these|previous|earlier|above)\b|其中|之中|前面|原清单|刚才|上一/) else { return false }
        let line = language.text
        let plural = line.contains(/\b(?:tasks|jobs|entries|items|every task|each task|all|group|batch|set)\b|(?:全[部体]|所有|每[项个条件]|[一这那]?[批组些])(?:的)?(?:任务|事项)?/)
        return plural && (originVerb || localDevice || sourceArgument != nil)
    }

    var combinesDevices: Bool {
        let text = language.text
        return (language.allDevices && !groupsByOrigin) ||
            text.contains(/\b(?:across|counting|including|on|from)\s+(?:both|all)\s+(?:macs|computers|devices)\b/) ||
            text.contains(/(?:两|二|所有|全部|各)(?:个|台)?(?:设备|电脑)(?:一起|合并|合计|都)|(?:不用|不再|不要|不)(?:按|区)?分设备/)
    }

    /// Only strip a source quantifier. Every other qualifier must
    /// still be parsed as part of the task predicate or left unresolved.
    var withoutDeviceQuantifier: String {
        language.text
            .replacing(/\b(?:(?:across|counting|including|on|from)\s+)?(?:both|all|every)\s+(?:macs?|computers?|devices?)\b(?:\s+together\b)?/, with: " ")
            .replacing(/(?:两|二|所有|全部|各)(?:个|台)?(?:设备|电脑)(?:一起算|一起|合并|合计|都)?|(?:不用|不再|不要|不)(?:按|区)?分设备了?/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    /// A bounded, self-contained workspace overview can be preceded by
    /// conversational context. Never treat a free-standing "from" in
    /// that background as a task source.
    var workspaceOverview: Bool {
        guard !quoted, language.workspace, language.states.isEmpty,
              !language.unsupportedFilter, !language.replyPredicate, !originVerb else { return false }
        let parts = language.text.split(whereSeparator: { "。.!！,，".contains($0) })
        guard let last = parts.last, parts.count <= 2 else { return false }
        if parts.count > 1 {
            let first = HomeWorkspaceLanguage(String(parts[0]))
            guard !first.workspace, first.states.isEmpty,
                  first.text.contains(/^(?:i(?:['’]ve|['’]m| have| am| was)\b|我?(?:刚|忙|才))/),
                  !first.text.contains(/项目|领域|工作|设备|时间|昨天|今天|\b(?:device|project|area|today|yesterday|since|only)\b/) else { return false }
        }
        var body = last.trimmingCharacters(in: .whitespaces)
        let clause = HomeWorkspaceLanguage(body)
        guard clause.words.contains("workspace") || body.contains("工作区"),
              !clause.words.isDisjoint(with: ["jobs", "tasks"]) || body.contains("任务"),
              !clause.words.isDisjoint(with: ["doing", "progress", "progressing", "coming"]) ||
                body.contains(/进度|进展|情况/) else { return false }
        // Once the subject and question type are known, consume only
        // grammatical words. An unknown modifier remains a restriction.
        if body.contains("工作区") {
            for token in ["工作区", "这些", "哪一步", "哪儿", "哪里", "到", "里", "中", "内"] + HomeOverviewQuery.chineseGrammar {
                body = body.replacingOccurrences(of: token, with: " ")
            }
        }
        let syntax = HomeOverviewQuery.grammar.union(HomeWorkspaceLanguage.scopeTokens)
            .union(["this", "coming", "along", "jobs"])
        return body.split { !$0.isLetter && !$0.isNumber }.allSatisfy { syntax.contains(String($0)) }
    }

    /// A navigation verb can carry a separate “what else?” clause.
    /// Every clause must still be navigation, never an extra predicate.
    var continuesListing: Bool {
        let clauses = language.text.split(whereSeparator: { ",，.。;；".contains($0) })
        guard clauses.count > 1 else { return false }
        return clauses.allSatisfy { clause in
            let part = clause.trimmingCharacters(in: .whitespaces)
            return HomeWorkspaceLanguage(part).continuation ||
                part.wholeMatch(of: /(?:继续|接着|往下)(?:说|讲|看|列)|go on|keep going/) != nil
        }
    }

    /// A qualifier in “the … task I asked about” can only validate
    /// the previous selection. It cannot open a new title search.
    var referenceQualifier: String? {
        if singleReplyInquiry,
           let match = language.text.firstMatch(of: /\bcheck\s+(?:the|that)\s+([\p{L}\p{N}-]+)\s+again\b/) {
            return String(match.1)
        }
        guard !quoted, !language.unsupportedFilter, !originVerb, !language.refersToList,
              !language.negatesStatus, !language.replyPredicate else { return nil }
        let line = language.text
        if let match = line.firstMatch(of: /\b(?:the|that) ([\p{L}\p{N}-]+) (?:task|job) i (?:asked|told) (?:you )?about$/) {
            return String(match.1)
        }
        if let match = line.firstMatch(of: /(?:刚才|上次|之前)(?:问|提)(?:你)?(?:过)?的(\p{Han}{2,10})(?:那|这)(?:一)?[项件条]/) {
            return String(match.1)
        }
        return nil
    }

    func verifiesReference(_ page: HomeOverviewPage) -> Bool {
        guard let name = referenceQualifier else { return true }
        guard page.rows.count == 1, let title = page.rows.first?.task?.title else { return false }
        if name.first?.isASCII == true {
            return HomeOverviewQuery.key(title).split(separator: " ").contains(Substring(name))
        }
        return title.localizedCaseInsensitiveContains(name)
    }

    var currentObjectProgress: Bool {
        guard !quoted, !language.unsupportedFilter, !language.replyPredicate, !originVerb, !groupsByOrigin else { return false }
        if referenceQualifier != nil { return true }
        let line = language.text
        return line.wholeMatch(of: /(?:它|这(?:一)?[个份项条]|那(?:一)?[个份项条])(?:现在|目前|后来|最后|的)*(?:进度|进展|情况)?(?:怎样|怎么样|如何|到哪了)了?/) != nil ||
            line.wholeMatch(of: /how(?:['’]s| is) (?:it|that one|this one) (?:going|doing|progressing)(?: now)?/) != nil ||
            line.contains(/\b(?:the|that) (?:task|job|one) i (?:asked|told|spoke) (?:about|of)\b/) &&
            !line.contains(/\b(?:from|device|project|area|yesterday)\b/)
    }
}


/// Subtraction is an operation on an already authorized population.
/// No task names, answer prose or list of accessible devices is stored.
enum HomeExclusion: Codable, Equatable, Sendable {
    case status(WorkStatus)
    case origin(UUID)
    case target(UUID)
    case task(UUID)
}

extension HomeListIntent {
    /// Only a complete filter directive can replace a status or lift a
    /// restriction. Parse the same original wording when restoring a cursor.
    var filterDirective: HomeTurnIntent.FilterEdit? {
        guard !quoted, !subject.ambiguous,
              language.words.contains("status") || language.words.contains("filter") || language.words.contains("exclusion") ||
                language.words.contains("restriction") || language.text.contains("状态") ||
                language.text.contains("排除") else { return nil }
        let text = subject.body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if text.wholeMatch(of: /(?:please )?(?:remove|clear|drop) (?:the )?exclusion(?: filter)?|请?(?:取消|解除|清除)排除(?:条件|限制|筛选)/) != nil {
            return .removeExclusion
        }
        if text.wholeMatch(of: /(?:please )?(?:remove|clear|drop) (?:the )?status (?:filter|restriction)|请?(?:取消|解除|清除)状态(?:限制|筛选条件|筛选)/) != nil {
            return .status([])
        }
        guard let prefix = text.prefixMatch(of: /(?:please )?(?:set|change|switch) (?:the )?status (?:filter )?to |请?(?:把|将)?状态(?:筛选条件|限制|筛选)?(?:改为|改成|换成)/) else { return nil }
        let value = HomeWorkspaceLanguage(String(text[prefix.range.upperBound...]))
        guard value.states.count == 1, !value.negatesStatus, !value.unsupportedFilter, !value.inclusiveScope,
              !value.text.contains(/\b(?:not|or|and|from|target|device|recent|last)\b|或者|设备|最近|发起/),
              Self.containsOnlyPredicates(value.text) else { return .unsupported }
        return .status(value.states)
    }
}

extension HomeTurnIntent {
    enum FilterEdit {
        case title(String), predicate(String, String, replacing: Bool), refresh, unsupported
        case status(Set<WorkStatus>), removeExclusion
    }

    /// Only a literal governed by an exclusion is a negative operand.
    /// The host will resolve that name inside the entire verified list.
    /// Never reinterpret an unverified negative operand as a selection.
    func filterEdit(in question: String, previous: HomeExclusion?) -> FilterEdit? {
        guard writing == .none, operation != .explanation else { return nil }
        if let edit = request.filterDirective { return releasedRole == nil ? edit : .unsupported }
        let language = request.language
        // An unbound or compound postfix must not become a positive device
        // selection. A quoted literal is never part of this operator.
        if request.subject.body.contains("除外") {
            guard let parts = subtraction else { return .unsupported }
            return .predicate(parts.subject, parts.predicate, replacing: false)
        }
        if let title = request.subject.label, !request.subject.ambiguous,
           let range = question.range(of: title, options: .literal) {
            let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let left = question[..<range.lowerBound].lowercased().trimmingCharacters(in: trim)
            let right = question[range.upperBound...].lowercased().trimmingCharacters(in: trim)
            let separated = left.hasSuffix("leave") && right.contains(/^out\b/)
            let next = right.replacing(/^(?:先|暂时|暂且)\s*/, with: "")
            let adjacent = HomeWorkspaceLanguage.exclusions.contains { value in
                let marker = value.trimmingCharacters(in: .whitespaces)
                return left.hasSuffix(marker) || next.hasPrefix(marker)
            }
            guard separated || adjacent else {
                // A non-adjacent negative qualifier cannot safely identify
                // a title for an affirmative lookup, even without a cursor.
                let negative = left.contains(/\b(?:except|omit|exclude|excluding|without|not)\b|不含|排除|不要|除去/) ||
                    left.contains(/\bleave\b/) && right.contains(/\bout\b/)
                return language.unsupportedFilter || negative ? .unsupported : nil
            }
            guard !left.contains(/\b(?:not|never|don['’]t)\b|不(?:要|用|必)|别|勿/),
                  !request.originVerb, !request.containsTargetRestriction, !request.localDevice,
                  !request.originClause.blocked, !language.replyPredicate, !language.negatesStatus,
                  !language.wantsComparison, !query.recent else { return .unsupported }
            // Reject other free labels rather than silently dropping them.
            let body = HomeWorkspaceLanguage.exclusions.reduce(language.withoutListReferences) {
                // Removing a quoted operand can leave only the operator,
                // with no trailing whitespace to delimit an English word.
                if $0.trimmingCharacters(in: trim) == $1.trimmingCharacters(in: trim) { return "" }
                return $0.replacingOccurrences(of: $1, with: " ")
            }.replacing(/\b(?:leave|out|now|other|others|rest)\b|暂时|暂且|先|其余|其他|剩下/, with: " ")
            return HomeListIntent.containsOnlyPredicates(body) ? .title(title) : .unsupported
        }
        // Refresh is explicitly distinct from paging. A new conversation
        // has no exclusion to refresh, even with the same search text.
        if previous != nil, language.text.contains(/\b(?:refresh|latest)\b|刷新|最新/),
           language.unsupportedFilter || language.text.contains(/\bleav(?:e|ing)\b.*\bout\b/) {
            guard !request.quoted, !request.originVerb, !request.containsTargetRestriction,
                  !request.localDevice, !language.replyPredicate, !language.negatesStatus,
                  !query.recent, !language.wantsComparison, !request.subject.ambiguous,
                  language.text.contains(/\b(?:previous|prior|same|that|the one|as before)\b|[这那]一?[项条个]|之前|原来|上次|刚才/),
                  !language.text.contains(/\b(?:yesterday|today|since|between|before noon)\b|昨天|今天|以来|上周|本周|上午/)
            else { return .unsupported }
            return .refresh
        }
        if let parts = subtraction {
            // Only an explicit switch may displace an existing exclusion.
            // A second ordinary subtraction would need both predicates.
            let prefix = parts.subject.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let replacing = prefix.wholeMatch(of: /(?:please )?instead|请?改(?:为|成)/) != nil
            return .predicate(replacing ? "" : parts.subject, parts.predicate, replacing: replacing)
        }
        return nil
    }

    /// A first turn has no cursor. Accept only a complete, standalone
    /// task inventory on the positive side; the other clause is checked
    /// separately as one exclusion. Replay uses the same base query.
    static func exclusionBase(_ subject: String) -> HomeOverviewQuery? {
        let text = subject.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let intent = HomeListIntent(text)
        guard intent.language.workspace, !intent.language.refersToList, !intent.language.unsupportedFilter,
              HomeListIntent.containsOnlyPredicates(text) else { return nil }
        let base = HomeOverviewQuery(text, initial: true, parsed: intent)
        guard base.focus == .progress, base.deviceRole == nil, base.terms.isEmpty,
              !base.replyCheck, !base.retryAdvice, !base.requiresList, !base.recent,
              !base.wantsPriority, base.positions.isEmpty, base.absolutePosition == nil,
              base.statuses == intent.language.states else { return nil }
        return base
    }

    /// Keep both sides of the operator. In particular, a status on
    /// the left must not silently become part of the negated predicate.
    var subtraction: (subject: String, predicate: String)? {
        guard writing == .none, !request.quoted, !request.subject.ambiguous else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let body = request.subject.body.lowercased().trimmingCharacters(in: trim)
        if let suffix = body.range(of: "除外") {
            guard suffix.upperBound == body.endIndex, !HomeWorkspaceLanguage(body).unsupportedFilter else { return nil }
            let clause = body[..<suffix.lowerBound]
            // A Chinese postfix governs only the final clause. Keep the
            // positive task population separate from the negative operand.
            let start = clause.lastIndex(where: { "，,；;。".contains($0) }).map { body.index(after: $0) } ?? body.startIndex
            return (String(body[..<start]), clause[start...].trimmingCharacters(in: trim))
        }
        // A negated display verb governs its entire operand. In particular,
        // splitting 列出 midway leaves a spurious qualifier on the device.
        let display = body.firstMatch(of: /\b(?:please )?(?:do not|don['’]t)\s+(?:list|show)\s+|请?(?:别|不要)列出/)?.range
        guard let marker = display ?? HomeWorkspaceLanguage.exclusions.compactMap({ body.range(of: $0) })
            .min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let predicate = String(body[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // A negative instruction about acting, an ordinary "without"
        // clause or a reply-coverage check has no device/status operand.
        let language = request.language
        guard !language.exceptionsOnly, !language.replyPredicate, !language.wantsComparison,
              language.workspace || !language.states.isEmpty || request.originVerb || request.containsTargetRestriction ||
                request.originClause.name != nil || request.originClause.blocked ||
                language.refersToList || request.earlierPopulation else { return nil }
        if predicate.contains(/^(?:actually )?(?:retry|send|approv|execut|cancel(?:ing|ling)|chang|resum)/) { return nil }
        return (String(body[..<marker.lowerBound]), predicate)
    }
}

extension ServerState {
    func homeExclusion(_ parts: (subject: String, predicate: String), caller: UUID) -> HomeExclusion? {
        guard (try? requirePairedDevice(caller)) != nil else { return nil }
        let subject = HomeWorkspaceLanguage(parts.subject)
        guard subject.states.isEmpty, !subject.negatesStatus, !subject.allDevices,
              !subject.text.contains(/\b(?:not|never|don['’]t)\b|不(?:要|用|必)|别|勿/),
              HomeListIntent.containsOnlyPredicates(subject.withoutListReferences.replacing(HomeListIntent.subsetCue, with: " ")),
              !parts.predicate.isEmpty, !HomeWorkspaceLanguage(parts.predicate).unsupportedFilter else { return nil }
        let devices = app.devices.compactMap { row -> (id: UUID, name: String)? in
            guard (try? requirePairedDevice(row.id)) != nil, let name = homeOverviewDeviceName(row.id) else { return nil }
            return (row.id, name)
        }
        // Resolve the operand after taking out the negative operator.
        // An assigned target and a submitting device are independent.
        let source: HomeOriginClause
        let target: UUID?
        if let binding = HomeOriginClause.assignment(parts.predicate, devices: devices) {
            guard case .resolved(let remainder, let id) = binding, remainder.name == nil else { return nil }
            source = remainder
            target = id
        } else {
            source = HomeOriginClause(parts.predicate, aliases: devices.map(\.name))
            target = nil
        }
        let language = HomeWorkspaceLanguage(source.predicate)
        guard !source.blocked, !language.negatesStatus, !language.inclusiveScope,
              !language.text.contains(/\b(?:not|never|or|and|yesterday|today|tomorrow|since|recent|last|page)\b|不是|不在|没有|或者|昨天|今天|最近|上周|本周|前天|页面/),
              HomeListIntent.containsOnlyPredicates(language.withoutListReferences
                .replacing(/^(?:the )?subset\b|[这那]一?部分$/, with: " ")) else { return nil }
        if let target { return language.states.isEmpty ? .target(target) : nil }
        if let name = source.name {
            let matches = app.devices.filter { homeOverviewDeviceName($0.id).map(HomeOverviewQuery.key) == name }
            guard language.states.isEmpty, matches.count == 1, let id = matches.first?.id,
                  (try? requirePairedDevice(id)) != nil else { return nil }
            return .origin(id)
        }
        guard !language.text.contains(/\b(?:from|device|computer|origin|target|on|by)\b|设备|电脑|来自|发起|提交/),
              language.states.count == 1, let status = language.states.first else { return nil }
        return .status(status)
    }
}
