import AidesCore
import Foundation

/// A restriction on a source can narrow a turn, never select a source.
/// The catalog, history, and existing per-passage vetoes still decide what
/// is eligible. In particular, a write prohibition grants no read access.
struct RecallDirections {
    private(set) var currentOnly = false
    private var rejectsChat = false
    var excludeChat: Bool { rejectsChat || requiresRange }
    private(set) var excludeSaved = false
    private(set) var prohibitSave = false
    private(set) var consultHistory = false
    private(set) var consultFacts = false
    private(set) var projectFactsOnly = false
    private(set) var chatOnly = false
    var exclusiveRecall: Bool { projectFactsOnly || chatOnly }
    /// A single resolution for automatic history and reviewed originals.
    /// A tail is an upper bound, never a grant to retrieve those messages.
    enum DialogueRange: Equatable, Sendable {
        case unrestricted, needsReview, tail(Int)
    }
    private(set) var dialogueRange = DialogueRange.unrestricted
    var requiresRange: Bool { dialogueRange != .unrestricted }
    var exactTail: Int? {
        if case let .tail(count) = dialogueRange { return count }
        return nil
    }
    private(set) var excludePreferences = false
    private(set) var readClauses = [String]()
    private(set) var hasOutputScope = false

    // Only a standalone request for a field of the previous response.
    // No reading verb, second directive, quotation, subject switch or
    // recipient restriction can be consumed as part of the field name.
    func asksForPreviousField(_ text: String) -> Bool {
        guard dialogueRange == .needsReview, !rejectsChat, !currentOnly, !exclusiveRecall,
              !prohibitSave, text.utf8.count <= 192 else { return false }
        let line = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return line.wholeMatch(of: /请?只(?:要|写|说|给(?:出)?|列出|回答)你上(?:一)?轮(?:回复里|回答中)?(?:给出?|说|提到|建议|推荐)的(?:那个)?(?:名字|名称|代号|别名|标题|编号|数值|金额|日期|时间|颜色)[。！？]?/) != nil ||
            line.wholeMatch(of: /(?:please )?(?:just|only|give me only|repeat only) the (?:name|title|alias|code|number|amount|date|time|colou?r) (?:from|in) your (?:previous|last) (?:answer|reply|response)[.!?]?/) != nil
    }

    var excludesRecall: Bool { currentOnly || excludeChat || excludeSaved }

    var requestsIndependentSource: Bool {
        !currentOnly && excludeChat != excludeSaved &&
            (excludeChat ? consultFacts : consultHistory)
    }

    /// Intersect the parsed operands. No second search for a count is
    /// allowed when a user presents a signed interval.
    private func reviewedCount(_ windows: [String:HistoryWindow]) -> Int? {
        guard !rejectsChat, !currentOnly, !projectFactsOnly else { return nil }
        var count: Int?
        let denyRest = /其[他它](?:的)?(?:都|一律)?(?:别|不用|不要)用/
        for (index, clause) in readClauses.enumerated() {
            guard clause.utf8.count <= 512 else { return nil }
            // An exception with no governing exclusion can mean the exact
            // opposite. Never let a count alone decide its polarity.
            if clause.hasPrefix("除了") {
                guard readClauses.indices.contains(index + 1),
                      readClauses[index+1].wholeMatch(of: denyRest) != nil else { return nil }
            }
            // A definition of one exchange is not another requested
            // interval. Accept only a whole, unqualified two-sided unit.
            if clause.wholeMatch(of: /(?:with )?(?:counting each question and (?:its|the|your) (?:answer|reply) as one (?:exchange|round|turn)|each (?:exchange|turn|round) (?:counting as|means) (?:my|a) question and (?:your|its|an) (?:answer|reply))/) != nil { continue }
            guard let number = windows[clause]?.pairCount else {
                if clause == "please" || clause == "请" ||
                    clause.wholeMatch(of: /for this (?:answer|reply|response|turn|request)/) != nil { continue }
                if clause.wholeMatch(of: /(?:and )?nothing else|不(?:参考|用|看)其他(?:内容|材料|来源)/) != nil {
                    guard count != nil else { return nil }
                    continue
                }
                if clause.wholeMatch(of: /一问一答(?:算|为|是)一轮|(?:(?:更早|再早|之前)的(?:都|一律)?(?:别|不用再|不要)(?:用|看|读)|(?:别|不要)(?:用|看|读)(?:再往前|更早|之前)的)/) != nil {
                    guard count != nil else { return nil }
                    continue
                }
                // An ambiguous counted source cannot masquerade as the
                // separate content question that follows the restriction.
                guard windows[clause] == nil else { return nil }
                // Another directive, a condition, or an ambiguous pronoun
                // cannot be satisfied by choosing a tail. Allow a separate
                // veto naming only saved facts.
                // Independently stated general chat consent cannot add
                // material to a signed suffix. Only a complete, unqualified
                // consent clause is compatible with a narrower selection.
                if consultHistory, clause.wholeMatch(of: /(?:(?:you|the model) (?:may|can) (?:read|consult|see|use) (?:the |our )?(?:previous conversation|chat history|earlier chat)|(?:允许|可以|可)(?:模型)?(?:参考|查阅|查看|读取?|使用)(?:我们)?(?:之前的|以前的|过去的)?(?:对话|聊天记录))/) != nil { continue }
                if clause.wholeMatch(of: /(?:please )?leave (?:the |my |our |all )?(?:stored |saved |confirmed )?project (?:memory|memories|facts) out/) != nil { continue }
                if clause.wholeMatch(of: /(?:please )?(?:(?:do not|don['’]t|never) (?:send|read|check|consult|use|include|pass(?: along)?)|(?:omit|exclude|leave out)(?: anything earlier and)?)(?: (?:any|all|the|our|my))? (?:saved )?project (?:memories|memory|facts)(?: this (?:time|turn|round))?|(?:这(?:一)?[轮次回]|本次|本轮)?(?:请)?(?:不要|不许|别|禁止)(?:查|查看|读|读取|翻|翻看|用|使用|发送|带上)(?:已保存的)?项目(?:记忆|事实)/) != nil { continue }
                // An independent permission cannot add facts to a
                // transcript-only grant or enlarge the selected interval.
                if clause.wholeMatch(of: /(?:项目记忆|project memor(?:y|ies))\s*(?:也|仍)?(?:可以|可|照常)(?:使用|用|读|查看)/) != nil { continue }
                if clause.wholeMatch(of: /前面的(?:先)?(?:放|搁)(?:在|到)?一边/) != nil,
                   readClauses.indices.contains(index+1), windows[readClauses[index+1]]?.pairCount != nil { continue }
                if clause.wholeMatch(of: denyRest) != nil, index > 0, readClauses[index-1].hasPrefix("除了") { continue }
                // No classification of the task or of its punctuation.
                // Preserve it verbatim for the model. A second source,
                // recipient, role, timing, exclusion or condition cannot
                // be resolved by the count in a different clause.
                guard !Self.qualifiesRange(clause) else { return nil }
                continue
            }
            let names = ["one":1,"two":2,"three":3,"four":4,"five":5,"six":6,
                         "一":1,"二":2,"两":2,"三":3,"四":4,"五":5,"六":6,"七":7,"八":8,"九":9,"十":10]
            guard count == nil, let value = Int(number) ?? names[number],
                  ReviewedInterval.turns.contains(value) else { return nil }
            count = value
        }
        return count
    }

    private static func qualifiesRange(_ clause: String) -> Bool {
        clause.contains(/问答|聊天|对话|消息|历史|上文|前文|轮|发言|原文|记录|附件|资料|文件|来源|记忆|模型|助手|助理|发给|转发|允许|授权|撤[回销]|限[于制]|等我|暂缓|推迟|排除|略过|忽略|如果|只|仅|不|先|别|除|昨[天晚日]|今天|上周|早于|晚于|\u{fffc}/) ||
        clause.contains(/\b(?:chats?|history|conversations?|messages?|turns?|exchanges?|rounds?|transcripts?|questions?|repl(?:y|ies)|answers?|responses?|memory|memories|sources?|records?|files?|model|assistant|user|except|unless|instead|if|before|after|since|until|yesterday|today|earlier|later|prior|without|not|no|never|only|solely|just|limit|restrict|scope|exclude|omit|ignore|skip|leave out|send|share|revoke|withdraw|wait|hold off|pause|permission|approval|consent|don['’]t)\b/)
    }

    // The negation governs "mind", not the read. Recognize only the
    // complete clause. This does not request a lookup or name a source.
    static func negatesObjection(_ clause: String) -> Bool {
        clause.wholeMatch(of: /\s*i (?:do not|don['’]t) mind (?:the model|you) (?:reading|seeing|using) (?:it|them)\.?\s*/) != nil
    }

    // Keep quoted material opaque. Analyze individual clauses so that,
    // for example, permission to consult notes cannot cancel a chat veto.
    init(_ original: String) {
        let plain = RecallPolicy.direct(original, quoteMarker: "\u{fffc}")
            .precomposedStringWithCompatibilityMapping.lowercased()
            .replacing(/[\u{200B}\u{2060}\u{FEFF}]/, with: "")
            .replacing(/[ \t\r\n]+/, with: " ")
            // A fronted object can be separated by a comma from its
            // governing prohibition. Do not join independent clauses.
            .replacingOccurrences(of: #"((?:^|[。!?；;,！?])\s*(?:(?:已保存的|保存的|之前的)?(?:项目|长期)?(?:记忆|偏好|事实|聊天记录|聊天历史|上文|前文))),\s*(?=(?:请|这次|本轮|本次|先){0,2}(?:不要|别|勿|不能|禁止|不许|不准|不用|不看|不读))"#, with: "$1", options: .regularExpression)
            .replacing(/\b(?:and|but) (?=(?:skip|ignore|exclude|do not|never|don['’]t|use|read|consult)\b)/,with:";")
        // Repeated pasted rows cannot change a clause-local veto. Keep
        // the read clauses in order, even when evaluating them only once.
        var evaluated = [String: Bool]()
        var windows = [String:HistoryWindow]()
        var bounded = false
        // A pronoun may carry a veto across a clause boundary. Never
        // propagate consent, or an antecedent through quoted material.
        var antecedent: (chat: Bool, facts: Bool)?
        // Only an explicit recipient in the immediately preceding clause
        // can resolve a pronoun in a positive model-input instruction.
        var previousModel = false
        var pendingPairVeto = false
        for part in plain.split(whereSeparator: { "。！？；，,;!?.\n".contains($0) }) {
            let clause = String(part).trimmingCharacters(in: .whitespaces)
            guard !clause.isEmpty else { continue }
            let previous = antecedent
            let precedingPairVeto = pendingPairVeto
            pendingPairVeto = false
            let addressedModel = previousModel
            previousModel = !clause.contains("\u{fffc}") && clause.contains(/\b(?:the model|the assistant)\b/)
            antecedent = nil
            if let read = evaluated[clause], previous == nil, !addressedModel, !precedingPairVeto, !clause.contains(/记忆|聊天|memor|history|transcript|conversation|chat/) {
                if read { readClauses.append(clause) }
                continue
            }
            if clause.rangeOfCharacter(from: .letters) == nil {
                readClauses.append(clause)
                continue
            }
            // Capture is a separate decision, including a withdrawal
            // following an earlier request to remember a value.
            if clause.contains(/(?:别|勿|无需|不用|不要|不能|不可|禁止|不许|不得)(?:再)?(?:记[下到录住入]|存(?:储|入|到|下|这)|写入|留下(?:任何)?记忆|保存)|\b(?:cancel|withdraw|revoke) (?:the |my )?(?:request|permission) to (?:remember|store|record|save)|\b(?:do not|don['’]t|never) (?:put|add|enter|update|change|modify|keep) .{0,96}(?:memor(?:y|ies)|saved|stored|it\b)|\bno (?:new )?memor(?:y|ies)\b|\bnot a request to (?:remember|store|record|save)\b/) {
                prohibitSave = true
            }
            // A write veto can coexist with an independent read ban.
            // Remove a clause from read analysis only if the entire
            // prohibition was proven to apply to mutation alone.
            if clause.contains(/(?:别|不要|禁止|不得|请勿|不能|不许)(?:再)?(?:记下|保存|记录|记住|存下|写入|存入|留存)|\b(?:do not|don['’]t|never|without|no) (?:record|store|save|retain|remember|log|recording|saving|storing|retaining)\b/) {
                prohibitSave = true
            }
            // A ban on storing the new reply does not address an
            // earlier chat. Keep the conservative saved-source ceiling
            // and do not produce even an unconfirmed memory suggestion.
            if Self.vetoesReplyCapture(clause) {
                prohibitSave = true
                excludeSaved = true
            }
            // A limit on what may be quoted is an output instruction
            // only when that verb takes the entire dated object. Do not
            // ignore a second action, destination or input restriction.
            if clause.wholeMatch(of: /(?:(?:please|just) )?(?:never|do not|don['’]t) (?:quote|repeat|recite) (?:anything|messages?|text) (?:older than|before|from before) (?:our |the )?(?:last|latest|most recent) (?:[0-9]+|[a-z]+) (?:exchanges?|turns?|messages?|rounds?)/) != nil {
                hasOutputScope = true
                if evaluated.count < 512 { evaluated[clause] = false }
                continue
            }
            // A final-answer edit does not veto evidence. Reject mixed
            // recipient or input instructions from this exception.
            if clause.contains(/(?:排除|去掉|移除|删去|略过|省略)|\b(?:leave|exclude|omit|remove)\b/),
               !clause.contains(/别|不要|不得|禁止|不能|不许|\b(?:not|never|without|don['’]t)\b/),
               clause.contains(/最终(?:答复|回答|回复|答案)|\bfinal (?:answer|reply|response)\b/),
               TurnOmission.explicitOutputLimit(clause) {
                hasOutputScope = true
                if evaluated.count < 512 { evaluated[clause] = false }
                continue
            }
            let writeOnly = Self.onlyRestrictsSaving(clause)
            if evaluated.count < 512 { evaluated[clause] = !writeOnly }
            if writeOnly {
                prohibitSave = true
                continue
            }
            readClauses.append(clause)
            if Self.exclusiveSource(clause) { currentOnly = true }
            let direct = RecallPolicy.vetoText(clause)
            if Self.negatesObjection(direct) { continue }
            let boundary = InputBoundary(direct)
            if boundary.newInput { currentOnly = true }
            if boundary.emptyChat { rejectsChat = true }
            let input = Self.modelOperand(direct, addressedModel: addressedModel)
            if input == .uncertainRecipient {
                rejectsChat = true
                excludeSaved = true
                excludePreferences = true
            }
            if boundary.projectBackground || input == .project {
                projectFactsOnly = true
                consultFacts = true
                rejectsChat = true
                excludePreferences = true
            }
            if input == .chat {
                chatOnly = true
                consultHistory = true
                excludeSaved = true
                excludePreferences = true
            }
            let conversation = direct.contains(/(?:从|自)(?:开聊|开始(?:聊天|对话)?|第一轮)(?:到现在|以来)|\bmessages? (?:we(?: have|['’]ve) )?(?:exchanged|sent)\b|\b(?:earlier|previous|prior) (?:questions?|replies|responses?)\b/)
            // A transcript could also be a file. It can carry a veto but
            // its bare name cannot authorize recall of chat history.
            let transcript = direct.contains(/\btranscript\b/)
            let namedChat = conversation || direct.contains(/(?:前文|上文|聊天历史|聊天记录|对话记录|旧(?:聊天|对话|消息)|(?:前面?|上|最近)[一二两三四五六七八九十0-9]+轮(?:问答|对话|聊天)|(?:先前|前面|之前|以前|上次|过去|此前|早先)(?:的|聊过?的)?(?:内容|消息|聊天|对话|问答|记录|几轮|聊过(?:什么|的))|\b(?:(?:earlier|prior|previous|past|preceding|old|last (?:one|two|three|four|five|six|\d+)) (?:chat|conversation|message|exchange|turn)s?|(?:conversation|chat) (?:history|log)|conversation so far|what (?:we|i|you) (?:discussed|said|wrote))\b)/)
            let namedFacts = direct.contains(/记忆|(?:已?保存(?:的|过的?)?|存储的|存下来?的|长期)(?:项目)?(?:偏好|事实|资料)|\b(?:memor(?:y|ies)|(?:saved|stored) (?:project )?(?:preferences?|facts?|notes?)|(?:facts?|preferences?|notes?) (?:saved|stored) (?:in|for) (?:the |our |my )?project)\b/)
            // A request not to touch a named source covers reading too.
            // An explicit instruction to leave it unchanged has already
            // been handled as write-only. Quoted wording names no source.
            if (namedChat || namedFacts),
               direct.contains(/^(?:please )?leave .+ alone(?: for (?:now|this (?:turn|question|request)))?$/),
               !clause.contains("\u{fffc}") {
                if namedChat { rejectsChat = true }
                if namedFacts { excludeSaved = true; prohibitSave = true }
                continue
            }
            let exposure = direct.contains(/模型|输入|请求里|接收方|\b(?:model|input|prompt|recipient)\b/)
            let access = direct.contains(/(?:参考|查|读|看|使用|依据|交给|转给|展示|对外|传给)|\b(?:consult|show|pass|access|read|use|see|send|available|rely)\b/)
            let refusal = boundary.objectsToAccess || direct.contains(/(?:不要|别|勿|不许|不能|不得|不用|不可)(?:再)?(?:拿来|拿去|拿)?(?:让|给|转|传|交|发|展|读|查|看|用)|\b(?:may not|should not|cannot|must not|neither|do not|never|don['’]t|leave out)\b/)
            // A withdrawal may describe an earlier grant rather than
            // repeat its original source name. This operand is negative
            // evidence only. In particular a bare "chat" cannot grant
            // recall or carry consent across a sentence.
            let chatObject = direct.contains(/聊天(?!助手|软件|工具|功能|窗口)|对话(?!框)|\b(?:chats?|conversations?|transcript)\b/)
            let revokesAccess = direct.contains(/(?:收回|撤销|撤回|取消)|\b(?:revoke|withdraw|rescind|cancel)(?:d|n|ing)?\b/) &&
                direct.contains(/(?:授权|准许|许可|准看|允许|同意|权限)|\b(?:consent|permission|authori[sz]ation|access|approval)\b/) &&
                !direct.contains(/(?:保存|写入|记录下来|存档|删除)|\b(?:save|write|store|record|delete|edit)\b/)
            let refersBack = previous != nil && !clause.contains("\u{fffc}") &&
                direct.contains(/(?:刚才|上面|原先|前面|之前|这|那)(?:的|给的)?(?:许可|允许|授权|同意|权限)|\b(?:that|this|previous|earlier|prior) (?:permission|consent|access|approval|authori[sz]ation)\b/)
            if revokesAccess {
                if namedChat || chatObject || (!namedFacts && refersBack && previous?.chat == true) {
                    rejectsChat = true
                }
                if namedFacts || (!chatObject && !namedChat && refersBack && previous?.facts == true) {
                    excludeSaved = true
                }
            }
            // A fronted source can be followed by a recipient-only clause
            // with an omitted direct object. Never carry a positive grant
            // across that boundary, or resolve through quoted content.
            let deliveryVeto = boundary.outsideInput || boundary.withheldFromModel
            // Bind a shared veto in either direction. "Both" refers to
            // the just-named pair only. An unresolved reference cannot
            // transmit a *grant* to another clause.
            let coordinated = namedChat && namedFacts
            let both = previous?.chat == true && previous?.facts == true &&
                direct.contains(/(?:两个|两者|这两(?:个|类|项|种)|二者|哪一?(?:种|样|项))都?|\b(?:both|either|neither)\b/)
            let deniedInput = direct.contains(/\b(?:do not|don['’]t|never|must not|cannot) (?:want (?:you|the model|the assistant) (?:to )?)?(?:pull|draw|use|read|consult|open|fetch|retrieve|access|see|using|reading|seeing|accessing|consulting|retrieving)\b/)
            if deniedInput && !namedChat && !namedFacts && !clause.contains("\u{fffc}"),
               direct.contains(/\b(?:either|both|neither)(?: of)? (?:these|those|the)(?: two)? (?:sources|places|inputs|collections)\b/) {
                pendingPairVeto = true
            }
            let anaphoric = !namedChat && !namedFacts &&
                (deliveryVeto || (both && (refusal || deniedInput)) || (refusal && (exposure || access) &&
                    direct.contains(/(?:它|这些|那些|上述|全都|一(?:条|项|个)也不)|\b(?:it|them|these|those|either)\b/)))
            let vetoOnlyChat = chatObject && (refusal || deniedInput || deliveryVeto || revokesAccess)
            let chat = namedChat || vetoOnlyChat || transcript || (anaphoric && previous?.chat == true)
            let saved = namedFacts || (anaphoric && previous?.facts == true)
            if !clause.contains("\u{fffc}"), namedChat || chatObject || transcript || namedFacts || boundary.retainedChat {
                antecedent = (namedChat || chatObject || transcript || boundary.retainedChat, namedFacts)
            }
            // An unquantified prohibition on the entirety of prior
            // messages governs that source. "Previous messages" has no
            // upper bound to apply to an independent, requested source.
            if clause.wholeMatch(of: /(?:please )?(?:do not|don['’]t|never) (?:read|check|consult|use|include|send|share) (?:the |our |my |any )?(?:previous|past|preceding) (?:messages|exchanges|turns|questions|replies|answers|responses)/) != nil {
                rejectsChat = true
                continue
            }
            // Store the result from the original clause, including any
            // negation. A transformed veto string must never prove consent.
            // A turn indexing *when* a source veto applies is not a
            // measure of past dialogue. Keep the original for all vetoes.
            let window = HistoryWindow(saved && !chat && refusal
                ? clause.replacing(/^这一轮(?=不|别|请勿|勿|禁止)/,with:"") : clause)
            let subset = window.hasAddress
            if subset { windows[clause] = window }
            if window.restrictsInput || (window.hasDeliveryLimit && !refusal) {
                bounded = true
            }
            // The operand of "only" must be the source itself. A
            // placement, format, or duration attached to the answer
            // doesn't authorize or exclude an independent input.
            if chat && !saved && !refusal && !subset && !vetoOnlyChat && Self.soleChatOperand(direct) {
                chatOnly = true
                consultHistory = true
                excludeSaved = true
                excludePreferences = true
            }
            if saved && !chat && !refusal && access &&
                direct.contains(/(?:只|仅)(?:从|用|参考|看|查阅)(?:我们|已经|已|确认|过|的|保存)*项目记忆|\b(?:(?:consult|use|read) only|only (?:consult|use|read)) (?:the |our |my )?(?:confirmed |saved )*project memor(?:y|ies)\b/) {
                projectFactsOnly = true
                consultFacts = true
                rejectsChat = true
                excludePreferences = true
            }

            // A restriction on sending a source applies even when nothing
            // forbids reading it locally. Do not conflate a prohibition on
            // release with a direction about the layout of a result.
            let staysHere = direct.contains(/(?:禁止|不能|不许|不可|不得)(?:离开|离机|外发|出境)|(?:只能|只许|必须)?留在(?:这|本)|\b(?:off[- ]limits|must (?:remain|stay)|(?:may|must|can) not leave|cannot leave|keep .+ on this|none of .+ (?:may|can|should) leave)\b/)
            let noRead = direct.contains(/(?:禁(?:止|用)|不能|不许|不准|不可以|不可|不要|不得|请勿|别|一律不)(?:再)?(?:参考|查|读|看|使用|用|取|调取|翻|检索|传|交|发|带|将|把)|(?:排除|忽略)(?:在|掉)?|(?:这次|本次|本轮|这轮|暂时|先|都|一律)?不(?:再)?(?:读|查|取用|参考|翻看|看|使用)|\b(?:exclude|skip|disregard|without|ignore|no (?:conversation|chat|earlier|prior|past|previous)|(?:keep|leave) .+ out of|(?:do not|don['’]t|never) (?:look|read|search|retrieve|check|consult|include|send|forward|pass|share|use|rely|access))\b/)
            let withheld = direct.contains(/(?:请)?(?:先)?(?:放|搁)(?:到|在)?一边|不用(?:再)?(?:读|查|看|使用)|\b(?:leaving|keeping) .+ out of\b|^not (?:our |the |my )?/)
            // Correlative negation governs both objects of the same
            // input operation. It does not require a separate recipient.
            // A quote, a ban on saving, or an output-only omission does
            // not establish a read operation.
            let pairedVeto = refusal && direct.contains(/\bneither\b.+\bnor\b/) &&
                direct.contains(/\b(?:use|read|consult|review|search|retrieve|access|fetch|check|include|give|send|share|pass|show|provide|consider|see|rely on|refer to|draw on)\b/) &&
                !TurnOmission.explicitOutputLimit(direct)
            let sourceVeto = (precedingPairVeto && coordinated) || (both && refusal) ||
                (deniedInput && !TurnOmission.explicitOutputLimit(direct))
            guard sourceVeto || pairedVeto || deliveryVeto || staysHere || noRead || withheld || boundary.omitSource || (refusal && (exposure || anaphoric || conversation)) else {
                // Preserve a separately requested source only on a direct
                // instruction to consult it. Neither a mention, a contrast
                // inside a quotation nor a negative is an affirmative read.
                if chat != saved && !revokesAccess && Self.consult(direct) {
                    if namedChat && !transcript { consultHistory = true }
                    if namedFacts { consultFacts = true }
                }
                continue
            }
            // A scoped veto (a specific turn or topic) must continue
            // through TurnOmission, not silently discard unrelated turns.
            if chat && !direct.contains(/(?:里|中)(?:有关|关于|提到|提及)|(?:里|中)?(?:所述|提[到及])的(?!全部|任何|所有)|\b(?:about|regarding|containing)\b/) {
                rejectsChat = true
            }
            if saved {
                excludeSaved = true
                if direct.contains(/偏好|\bpreferences?\b/) { excludePreferences = true }
            }
        }
        // A memory veto cannot by itself make chat available. Resolve
        // a separate, explicit reference to this conversation only after
        // all clauses have had a chance to withhold it. No other source,
        // binding, instruction or lookup bit is changed here.
        if excludeSaved, !rejectsChat, !currentOnly, !projectFactsOnly, !consultHistory,
           readClauses.contains(where: Self.requestsThisChat),
           !readClauses.contains(where: { $0.contains(/若|如果|假如|除非|等我|同意后|批准后|先别|暂缓|撤[销回]|作废|是否|能否|可否|\b(?:if|unless|until|wait|withdraw|revoke)\b/) }) {
            consultHistory = true
        }
        // General permission and the narrower request may occur in
        // either order. Vetoes and unaccounted qualifiers always win.
        let closed = !windows.isEmpty && readClauses.contains {
            $0.wholeMatch(of: /(?:and )?nothing else|不(?:参考|用|看)其他(?:内容|材料|来源)/) != nil
        }
        // A request for just the assistant's message is not a request
        // for its paired user message. The range picker only signs pairs.
        let assistantOnly = plain.contains(/[仅只](?:允许|许|能|准|可)?(?:你|模型)?(?:查阅|查看|参考|读(?:取)?|看|用)(?:你|助手)?的?上(?:一)?条(?:助手|助理|你)?的?(?:回答|回复|原文|答复|消息)/)
        if assistantOnly || bounded || closed || (!windows.isEmpty && consultHistory) {
            excludeSaved = true
            excludePreferences = true
            dialogueRange = assistantOnly ? .needsReview : reviewedCount(windows).map(DialogueRange.tail) ?? .needsReview
        }
    }

    /// Detect a ceiling on conversation input before resolving any
    /// selection. A quantity is not proof of either its unit or its
    /// position. Ambiguous units still block an automatic history tail.
    private struct HistoryWindow {
        let hasAddress, restrictsInput, hasDeliveryLimit: Bool
        private(set) var pairCount: String?

        /// The unit, extent and direction belong to the operand, not to
        /// a particular reading verb. A message is never a complete pair.
        /// Unknown size or direction may veto, but cannot approve a range.
        private struct Operand {
            enum Unit { case pair, unpaired }
            enum Direction { case tail, other, unspecified }
            let range: Range<String.Index>
            let amount: String?
            let direction: Direction
            let unit: Unit

            static func parse(_ text: String) -> Operand? {
                // Resolve quantity on either side of the direction. The
                // preceding and following words remain available for the
                // independent instruction and recipient checks.
                let english = text.firstMatch(of: /\b(?:(?:most recent|latest|last|final|past|previous|preceding|earliest|first) |(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|\d+) )(?:(?:most recent|latest|last|final|past|previous|preceding|earliest|first|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|\d+) )?(?:(?:full|whole|complete|conversation|chat|dialogue|entire|consecutive) ){0,3}(?:(?:rounds?|pairs?) of )?(?:questions? and your (?:replies|answers?) to (?:it|them)|questions?[ -]and[ -](?:answers?|replies)|q\s*&\s*a|turns?|rounds?|messages?|exchanges?|questions?|replies|reply|responses?|answers?|prompts?|pairs?(?! of\b))(?: pairs?)?\b/)
                let chinese = text.firstMatch(of: /(?:(?:最近|最新|刚才|之前|前面|最后|最末|上|最早|开头|往回|向前|往前|紧挨着这条消息)(?:的|看|查|读|翻)?\s*(?:[零一二两三四五六七八九十百0-9]+\s*)?|[零一二两三四五六七八九十百0-9]+\s*(?:个?最近的?)?)(?:一问一答|(?:轮|回合)(?:完整的?)?(?:问答|对话|聊天)?|次(?:提问|发言)(?:和|以及|及|连同)(?:(?:你)?对应的?|你的)(?:回答|答复|回复)|(?:次|组|条|对|个)(?:的)?\s*(?:完整的?)?(?:一问一答|问答|提问|发问|聊天|对话|消息|交谈|问话|问题|答复|回答|发言))/)
                if let match = chinese, english.map({ match.range.lowerBound < $0.range.lowerBound }) ?? true {
                    let noun = String(match.output).replacing(" ",with:"")
                    let paired = noun.contains(/(?:(?:轮|回合)(?:完整的?)?(?:聊天|对话)?|问答|一问一答|对应的?(?:回答|答复|回复))$/) ||
                        (text[..<match.range.lowerBound].hasSuffix("我") && noun.contains(/次提问(?:和|以及|及|连同)你的(?:回答|答复|回复)$/))
                    let suffix = noun.contains(/最近|最新|刚才|最后|最末|^上|往回|往前|向前|紧挨着这条消息/)
                    // The 一 in 一问一答 is a unit, not the quantity.
                    let number = noun.replacing("一问一答", with: "").firstMatch(of: /[零一二两三四五六七八九十百0-9]+/).map { String($0.output) }
                    let implicit = noun.hasSuffix("一问一答") || noun == "上轮" || noun == "上回合"
                    return Operand(range:match.range, amount:number ?? (implicit ? "1" : nil),
                                   direction:suffix ? .tail : .other, unit:paired ? .pair : .unpaired)
                }
                if english == nil,
                   let pair = text.firstMatch(of: /\bpair of (?:q\s*&\s*a|question[ -]and[ -]answer) rounds (?:directly|immediately) (?:preceding|before) this (?:question|message)\b/) {
                    return Operand(range: pair.range, amount: "2", direction: .tail, unit: .pair)
                }
                guard let match = english else { return nil }
                let noun = String(match.output)
                // A pair of question-answer messages is one round. A
                // pair of turns or exchanges has no such unique reading.
                let addressed = noun.contains(/\bquestions? and your (?:replies|answers?) to (?:it|them)$/) &&
                    text[..<match.range.lowerBound].hasSuffix("my ")
                let paired = addressed || !noun.contains(/\b(?:pairs?|rounds?) of (?:turns?|exchanges?|rounds?)\b/) &&
                    noun.contains(/\b(?:turns?|rounds?|exchanges?|questions?[ -]and[ -](?:answers?|replies)|q\s*&\s*a)(?: pairs?)?$/)
                let directions = noun.matches(of: /\b(?:most recent|latest|last|final|past|previous|preceding|earliest|first)\b/)
                let suffix = directions.count == 1 && noun.contains(/\b(?:most recent|latest|last|final)\b/)
                let amounts = noun.matches(of: /\b(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|\d+)\b/)
                // Repeated quantities can indicate a correction or a
                // different unit. Never use the first one as authority.
                if amounts.count > 1 || directions.count > 1 {
                    return Operand(range:match.range, amount:nil, direction:.other, unit:paired ? .pair : .unpaired)
                }
                let number = amounts.first.map { String($0.output) }
                let implicit = noun.contains(/\b(?:turn|round|exchange|question[ -]and[ -]answer|q\s*&\s*a)(?: pair)?$/)
                return Operand(range:match.range, amount:number ?? (implicit ? "1" : nil),
                               direction:directions.isEmpty ? .unspecified : (suffix ? .tail : .other),
                               unit:paired ? .pair : .unpaired)
            }
        }

        /// Both sides of the operand must be fully accounted for. Keep
        /// only the original request on the wire, never these forms.
        private static func exactPairCount(in clause: String, operand: Operand) -> String? {
            guard operand.unit == .pair,
                  let count = operand.amount else { return nil }
            let before = String(clause[..<operand.range.lowerBound]).trimmingCharacters(in:.whitespaces)
            let after = String(clause[operand.range.upperBound...]).trimmingCharacters(in:.whitespaces)
            let tail = after.isEmpty || after.wholeMatch(of: /(?:and )?nothing else|alone|only/) != nil || after.wholeMatch(of: /(?:in|of) (?:this|our) (?:chat|conversation)/) != nil
            switch operand.direction {
            case .other: return nil
            case .unspecified:
                // A backward distance is relative to the current request
                // only when neither end specifies a different anchor.
                if before.wholeMatch(of: /(?:please )?(?:go|look) back/) != nil, after == "and no further" { return count }
                if tail, before.wholeMatch(of: /(?:please )?(?:go|look) back (?:only|just|at most|no more than|up to)/) != nil {
                    return count
                }
                guard before.wholeMatch(of: /(?:please )?(?:limit|restrict) the model to(?: the| our)?/) != nil,
                      after.wholeMatch(of: /immediately (?:before|preceding) (?:this question|this message)/) != nil,
                      clause[operand.range].wholeMatch(of: /[a-z0-9]+ (?:rounds?|turns?|exchanges?)/) != nil else { return nil }
                return count
            case .tail: break
            }
            // Match an action, an optional recipient and a ceiling.
            // Bare "my" is confined to questions paired with their own
            // replies, not to an arbitrary collection of messages.
            if before.wholeMatch(of: /nothing (?:before|earlier than)(?: our| the)?/) != nil,
               after.wholeMatch(of: /is (?:available|allowed)(?: for this (?:turn|question|one))?/) != nil { return count }
            // A permission may follow its object. Only the complete
            // predicate can prove an exclusive, two-sided suffix.
            if ["", "our", "the"].contains(before),
               after.wholeMatch(of: /(?:is|are) all (?:you|the model) (?:may|can) (?:consult|use|see|read)/) != nil { return count }
            if ["我", "我们"].contains(before),
               after.wholeMatch(of: /(?:你|模型)?(?:可以|可|能)(?:看|查阅|参考|使用|读取?)/) != nil { return count }
            if tail {
                let action = before.replacing(/^(?:please )?/, with: "")
                let mine = action.hasSuffix(" my")
                let completePair = clause[operand.range].contains(/questions? and your (?:replies|answers?) to (?:it|them)$/)
                if !mine || completePair {
                    let verb = action.replacing(/\s(?:our|the|my)$/, with: "")
                        .replacing(/^(?:only|just|solely)\s/, with: "")
                        .replacing(/\s(?:only|just|at most|no more than|up to)$/, with: "")
                    if verb.wholeMatch(of: /(?:(?:the|our) )?(?:history |input |reading )?scope is|(?:look|go) back no further than|(?:the )?only (?:history|messages?) (?:you|the model) may (?:consult|use|read) is/) != nil { return count }
                    if verb.wholeMatch(of: /(?:give|show|send) the model|let the model (?:see|use|read)|use|using|read|consult|include|go by|refer to|(?:limit|restrict) the model to|stick to|(?:base|ground) (?:your |the )?(?:answer|reply|response) (?:solely|only|exclusively) on/) != nil { return count }
                }
            }
            if ["","the","our"].contains(before), ["only","alone","nothing else"].contains(after) { return count }
            if tail, before.wholeMatch(of: /(?:only|just|at most)(?: the| our)?/) != nil { return count }
            if before.wholeMatch(of: /(?:please )?(?:share|show|send|give|pass|provide|forward) (?:only|just|exactly)(?: the| our)?/) != nil,
               after.wholeMatch(of: /(?:with|to) (?:the )?(?:model|assistant)/) != nil { return count }
            // A topicalized transcript only qualifies an immediately
            // following ceiling. Retain every condition, negation,
            // participant and time expression on either side of it.
            let prefix = before.replacing(" ",with:"")
                .replacing(/^(?:聊天|对话)(?:记录)?(?:也)?(?=只|仅|最多|至多)/,with:"")
            if after.isEmpty, prefix.wholeMatch(of: /(?:只|仅)(?:用|使用|给你|让你看|给模型)(?:离现在)?|(?:参考|读取|查阅)范围(?:是|为)/) != nil { return count }
            if after.isEmpty, prefix == "除了", clause[operand.range].hasPrefix("紧挨着") { return count }
            if prefix.wholeMatch(of: /(?:请)?(?:这次|本次)?(?:就|仅|只)?(?:从|在|根据|依据)(?:刚才|之前)?/) != nil,
               after.wholeMatch(of: /(?:里|中)(?:找|查找|看|查)|(?:来)?(?:答|回答)/) != nil { return count }
            if prefix.wholeMatch(of: /(?:请)?(?:这次|本次)?(?:我)?(?:(?:只|仅)(?:准|许|能|可|允许)?(?:把|使用|用|查看|看|参考|读取?|(?:让|给)?模型(?:读|看|参考))|(?:把|将)?(?:参考|查阅|读取)?范围(?:(?:限定|限制)在|限于))(?:我|我们)?/) != nil,
               ["","交给模型","发给模型","给模型看","里","中"].contains(after) { return count }
            if clause[operand.range].contains(/^(?:往回|往前|向前)/) {
                if ["","请"].contains(prefix), ["就好","即可","就够了","为限"].contains(after) { return count }
                if after.isEmpty, prefix.wholeMatch(of: /(?:请)?(?:只|仅|最多|至多)/) != nil { return count }
            }
            return nil
        }

        private static func unresolvedInput(_ clause: String) -> Bool {
            guard !TurnOmission.explicitOutputLimit(clause) else { return false }
            // Event anchors are not indices. Require a direction on a
            // conversation read, not a date attached to the requested work.
            if clause.contains(/\b(?:use|using|read|consult|review|based on|refer to|look at) (?:the |our |this |my )?(?:chat|conversation|messages?|discussion|transcript|history)\b.*\b(?:since|after|before|starting (?:at|from)|beginning (?:at|with))\b/) ||
                clause.contains(/(?:从|自)(?:(?:我|你|我们|助手)(?:说|提|发|写|聊)|(?:上次|之前|刚才)?(?:聊天|对话|消息)).*(?:起|开始)(?:再|往后)?(?:查阅|看|读|参考|翻)/) {
                return true
            }
            guard clause.contains(/(?:只|仅|限于|范围|最多|至多|禁止|不[许准让要]|别读)|\b(?:only|solely|just|nothing|scope|limit|exclude|never|don['’]t|do not|no further)\b/) else { return false }
            // Count-free narrowing still applies to a time period or
            // one side of a conversation. A general chat-only request
            // remains governed by the independent source policy.
            let role = clause.contains(/(?:用户|助手|助理|我|你)(?:自己|本人|这边|那边)?(?:的|写|发|说|提|给)|\b(?:(?:my|your) (?:own )?(?:messages?|questions?|repl(?:y|ies)|answers?|posts?|words)|(?:assistant|user)(?:['’]s)? (?:messages?|questions?|repl(?:y|ies)|answers?|posts?)|(?:from|by) (?:me|you|the (?:user|assistant))|(?:i|you) (?:wrote|sent|said|asked))\b/)
            let timing = clause.contains(/最近|最后|最末|昨[夜天晚日]|今天|今日|上周|刚才|对应|一问一答|\b(?:last|latest|recent|preceding|(?:today|yesterday)(?:[’']s)?|between|before|after|since)\b/)
            guard role || timing else { return false }
            let material = clause.contains(/聊天记录|对话记录|消息|问答|一问一答|发言|(?:我|你|用户|助手|助理)(?:自己)?(?:写|发|说)的(?:内容|话)|(?:我的|你的|(?:用户|助手|助理)的?)(?:提问|答复|回复|回答|原话)|\b(?:chat history|conversation history|transcript|messages?|exchanges?|questions?|replies|answers?|q\s*&\s*a|(?:my|your|assistant['’]s|user['’]s) (?:responses?|words)|what (?:i|you) (?:wrote|sent|said|asked))\b/)
            let read = clause.contains(/参考|查|读取?|翻看|看|用|给模型|范围|发给|交给|\b(?:use|using|read|consult|review|include|pass|send|see|show|access|check|scope|exclude|look (?:(?:only|solely|just) )?at|refer (?:(?:only|solely|just) )?to)\b/)
            return material && read
        }

        init(_ clause: String) {
            let operand = Operand.parse(clause)
            // A quantity immediately governed by an output verb can
            // count new questions. Exempt only a complete instruction
            // with no temporal qualifier, source, recipient or remainder.
            if let operand, operand.range.upperBound == clause.endIndex,
               clause[..<operand.range.lowerBound].wholeMatch(of: /(?:please )?(?:(?:only|just) (?:ask|answer)|(?:ask|answer) (?:only|just)) |(?:请)?(?:只|仅)(?:问|回答)/) != nil,
               clause[operand.range].wholeMatch(of: /(?:[零一二两三四五六七八九十百0-9]+个问题|(?:one|two|three|four|five|six|seven|eight|nine|ten|[0-9]+) questions?)/) != nil {
                hasAddress = false
                restrictsInput = false
                hasDeliveryLimit = false
                return
            }
            // Directionless "rounds of <activity>" does not locate
            // messages. A complete work estimate has no input operand.
            if let operand, operand.direction == .unspecified,
               clause[..<operand.range.lowerBound].wholeMatch(of: /(?:(?:just|only) )?/) != nil,
               clause[operand.range].hasSuffix("rounds"),
               clause[operand.range.upperBound...].wholeMatch(of: /\sof [a-z]+ing (?:to go|left|remaining)/) != nil {
                hasAddress = false
                restrictsInput = false
                hasDeliveryLimit = false
                return
            }
            // Recognizing a limit on the input is separate from proving
            // its width. A role, a time interval or an unknown unit is not
            // a request for the ordinary recent pairs.
            guard let operand else {
                hasAddress = Self.unresolvedInput(clause)
                restrictsInput = hasAddress
                hasDeliveryLimit = false
                return
            }
            hasAddress = true
            let start = operand.range.lowerBound
            // A limiting operator must govern the input. A trailing
            // "in just one sentence" governs the output instead.
            let before = clause[..<start]
            let exclusive = before.contains(/只|仅|限定|限制|限于|最多|至多|不超过|范围|除了|\b(?:scope|no further|nothing before)\b|\b(?:only|just|solely|exclusively|exactly|at most|up to|no more than|limit(?:ed|ing)?|restrict(?:ed|ing)?|confine(?:d)?|stick to)\b/)
            let trailing = clause[operand.range.upperBound...].contains(/(?:为限|以内|就好|即可|就够|以外.*(?:不用|别用|不许))|\b(?:only|alone|at most)\s*$/)
            // A complete read of an addressed source always constrains
            // automatic history too. An exception, unknown unit or
            // incomplete qualifier can only produce a review requirement.
            pairCount = Self.exactPairCount(in:clause, operand:operand)
            let source = before.contains(/(?:就从|只从|按|从|根据|依据|限于|基于|参考|看|查阅|读取|使用)|\b(?:go by|refer to|from|rely on|use|using|read|consult|based on)\b/)
            let qualification = clause[operand.range.upperBound...].contains(/(?:以外|除外|不要|别用|(?:可以|可|才准|允许)(?:看|查|用|读|参考))|\b(?:without|except|excluding|nothing else|(?:is|are) all)\b/)
            restrictsInput = pairCount != nil || exclusive || trailing || qualification ||
                clause.contains(/\b(?:no further|no earlier)\b/) ||
                (source && operand.direction != .unspecified)
            let exposure = clause.contains(/模型|助手|输入|请求里|接收方|\b(?:model|assistant|input|prompt|recipient)\b/)
            let delivery = clause.contains(/\b(?:share|show|give|pass|provide|forward|send|include|supply|feed)\b|(?:给|交给|转给|发给|传给)(?:它|模型|助手)/)
            let access = clause.contains(/(?:参考|查|读|看|使用|依据|交给|转给|展示|对外|传给)|\b(?:consult|show|pass|access|read|use|see|send|available|rely)\b/)
            let bound = clause.contains(/(?:只|仅)(?:把|从|能用|能看|可用|用|允许)|\b(?:only|solely|exclusively|just|exactly|at most|no more than)\b|(?:仅限|最多|不超过)/)
            hasDeliveryLimit = (bound && (access || exposure || delivery)) || (delivery && exposure)
        }
    }

    /// Interpret the destination and its input independently of how
    /// stored data is retained. All these restrictions are monotonic.
    /// Only a positively named project source can be an independent
    /// request. A pronoun can carry a veto, never a read permission.
    private struct InputBoundary {
        let newInput, emptyChat, retainedChat, objectsToAccess: Bool
        let projectBackground, omitSource: Bool
        let outsideInput, withheldFromModel: Bool

        init(_ text: String) {
            let negate = text.contains(/\b(?:not|never|don['’]t|without)\b|(?:不要|并非|不是|无需|别)/)
            let model = text.contains(/\b(?:model|assistant)\b|模型|助手/)
            let destination = model || text.contains(/(?:输入|上下文|给它|让它)|\b(?:prompt|input|context|reach it)\b/)
            // A source outside a recipient's visibility, and a veto on
            // delivering a source to it, both limit what may enter a frame.
            // No reference to storage lifetime or answer format is needed.
            outsideInput = destination && text.contains(/(?:模型|助手|输入|上下文|它)(?:所|可以|能|能够|可)?(?:看见|看到|查看|读取|读到|访问|使用|可见)?(?:的)?(?:范围|视野)(?:之|以)?外|\boutside (?:the |its )?(?:model['’]s |assistant['’]s )?(?:input|context|view|reach)\b/)
            withheldFromModel = destination && text.contains(/(?:别|勿|不要|不能|不许|不得|不准|禁止)(?:再)?(?:传|发|转|交|提供|展示|送|递交|发送|传递)?给(?:它|模型|助手)|(?:别|不要|不许|不能)让(?:它|模型|助手)(?:读取?|看|接收)|\b(?:none of|neither|no)\b.{0,90}\b(?:reach|enter|go to|be available to|be sent to)\b|\b(?:must not|should not|may not|cannot|never) (?:reach|enter|go to|be sent to)\b/)
            let clean = text.contains(/\b(?:clean|empty|fresh|blank) (?:slate|(?:chat |conversation )?context)\b/)
            let start = text.contains(/\b(?:give|start|begin|use|work|answer|respond)\b/) && !text.contains(/\b(?:name|title|heading|example|translate|rewrite|quote)\b/)
            let chatContext = text.contains(/\b(?:conversation|chat) context\b/)
            let restart = clean && start && !negate && (model || chatContext)
            emptyChat = restart
            let firstInput = text.contains(/(?:材料|资料|输入|上下文|信息|内容)(?:只|就)?(?:从|自)(?:当前|本|这)(?:一)?(?:条|句|次输入)(?:消息)?(?:开始|起算|起)/)
            newInput = (firstInput && model && !negate) || (restart && !chatContext)
            retainedChat = text.contains(/\b(?:keep(?:ing)?|retain(?:ing)?|sav(?:e|ing)|preserv(?:e|ing)) (?:the |our |this |my )?(?:chat|conversation)\b/)
            let objection = text.contains(/\b(?:i (?:mind|object to|oppose)|i(?: am|['’]m) against)\b/)
            let seeing = text.contains(/\b(?:see(?:ing)?|access(?:ing)?|read(?:ing)?|receiv(?:e|ing))\b/)
            objectsToAccess = model && objection && seeing && !negate
            projectBackground = !negate && model && seeing &&
                !text.contains(/\u{fffc}|\b(?:if|unless|suppose|whether|except|not yet)\b/) &&
                text.contains(/\bonly (?:background|context|source|material|input)\b.{0,54}\b(?:is|are) (?:the |our |my )?(?:confirmed |saved )*project memor(?:y|ies)\b/)
            omitSource = !negate && text.contains(/^(?:please )?(?:leave out|omit)\s+/) &&
                !text.contains(/\b(?:from|in|of) (?:the |your |my )?(?:final )?(?:answer|response|reply|output|summary)\b/)
        }
    }

    private enum ModelOperand { case chat, project, uncertainRecipient }

    /// "Only" governs the object of an input verb, never the location
    /// where an answer is printed. Consume the complete source phrase.
    /// Resolve the receiver, not the source, by an adjacent pronoun.
    private static func modelOperand(_ clause: String, addressedModel: Bool) -> ModelOperand? {
        guard clause.utf8.count <= 384,
              let directive = clause.wholeMatch(of: /(?:please )?(?:let (the model|the assistant|it)|(?:the model|the assistant) (?:may|can|should)) (?:see|access|receive|read|use|consult) (?:only|solely) (.+)/) else { return nil }
        let source = directive.2
        let ambiguous = directive.1 == "it" && !addressedModel
        if source.wholeMatch(of: /(?:the |our |this |my )?(?:chat history|conversation history|previous messages|earlier messages|previous exchanges)/) != nil { return ambiguous ? .uncertainRecipient : .chat }
        if source.wholeMatch(of: /(?:the |our |my )?(?:confirmed |saved )?project (?:memor(?:y|ies)|facts?)(?: (?:that )?i(?: have|['’]ve)? confirmed)?/) != nil { return ambiguous ? .uncertainRecipient : .project }
        return nil
    }

    private static func soleChatOperand(_ text: String) -> Bool {
        let command = text.replacing(/^(?:这次|本次|本轮|请|这回|这一问|(?:for (?:this|the current) (?:question|request|answer) |please |(?:you|the model) (?:may|can) ))/, with:"")
        if command.wholeMatch(of: /(?:只|仅)(?:能|可)?(?:读取?|使用|用|参考|查阅|查看|从|根据|依据)(?:我们|本次|这个|本|之前|先前|的)*(?:聊天记录|聊天历史|对话记录|上文|前文|之前的消息)(?:中|里)?(?:找依据|回答|作答|作为依据)?/) != nil { return true }
        return command.wholeMatch(of: /(?:(?:only|solely) (?:consult|use|read|refer to)|(?:consult|use|read|refer to) (?:only|solely)) (?:the |our |this )?(?:chat history|conversation history|previous messages|earlier messages|previous exchanges)(?: to answer(?: this question)?)?/) != nil
    }

    private static func vetoesReplyCapture(_ clause: String) -> Bool {
        clause.wholeMatch(of: /(?:请)?(?:别|不要|不许|禁止|请勿)(?:把|将)(?:本次|这次|本轮|这一轮)的?(?:回答|答复|回复)(?:存入|存进|保存到|写入)(?:项目|长期)记忆/) != nil
    }

    private static func requestsThisChat(_ clause: String) -> Bool {
        if clause.wholeMatch(of: /(?:本次|这次|本轮)?(?:这段|本次|本)?(?:聊天|对话)(?:记录)?(?:可以|允许|可)(?:往回看|回看|翻看|查阅)/) != nil { return true }
        // A deictic subject must be this chat, not some other chat
        // or a subset of messages from one participant.
        guard let source = clause.prefixMatch(of: /^(?:请)?(?:就)?(?:根据|参考|依据)(?:咱们|我们)?(?:这段|这次|本次|本)(?:聊天|对话)(?:记录)?/) else { return false }
        let task = String(clause[source.range.upperBound...])
        return task.isEmpty || (task.contains(/^(?:来|帮我|请)?(?:列|写|给|做|生成|整理|总结|回答|告诉|规划)/) &&
            !qualifiesRange(task))
    }

    private static func consult(_ text: String) -> Bool {
        guard !text.contains(/\u{fffc}|[不没无别禁勿]|(?:如果|假如|是否|除了)|\b(?:if|unless|not|no|without|except|never|don['’]t|refuse)\b/) else { return false }
        // Consult only a positively named, independently eligible source.
        // "Keep on file" alone does not authorize model input.
        if text.wholeMatch(of: /you(?: are|['’]re) welcome to (?:read|check|use|consult) (?:our |the |my )?(?:(?:previous|past|earlier) (?:chats?|conversations?)|chat history|(?:saved |confirmed )?project (?:memory|memories|facts))/) != nil { return true }
        if !text.contains(/(?:能否|可否|等我|除非|之前先|之后再)|\b(?:whether|before|until|after|once|only if|suppose|deny|mind|neither|nor)\b/),
           text.contains(/^(?:这(?:一)?[轮次回]|本(?:次|轮))?(?:我想|我|请)?(?:允许|准许|请|让)模型(?:参考|查阅|查看|读取?|使用)|(?:可以|允许|可)(?:照常|继续)?(?:查阅?|查看|读取?|参考|使用)$|^(?:i mean |i agree that )?(?:the model|you) (?:may|can|has permission to|is allowed to) (?:see|read|check|consult|use|access)\b/) { return true }
        return text.contains(/^(?:请|这次|本轮|本次|但)?(?:只|仅|可以|可|允许|只允许|准许)?(?:参考|读取?|翻|查看|看|用|使用|查阅|查一下|查(?=之前的聊天记录|聊天记录|项目记忆|前文|上文)|保留|以)|(?:准许使用|可用|为准|作依据)$|^(?:please )?(?:go ahead and )?(?:(?:you|we) (?:can|may) )?(?:use|read|consult|check|look up|base this on)\b|\b(?:is|are) allowed$/)
    }

    private static func exclusiveSource(_ clause: String) -> Bool {
        guard !clause.contains(/(?:不要|别|不必|无需|不应|不只是|并非|不是)(?:再)?(?:把|将|只|仅|限)|\b(?:do not|don['’]t|never|not) (?:limit|restrict|confine|treat|only|just|use only)\b/) else { return false }
        if clause.wholeMatch(of: /(?:please )?(?:use |read |send )?(?:only (?:this|the current) (?:message|question|input|prompt)|(?:this|the current) (?:message|question|input|prompt) only)/) != nil { return true }
        // A demonstrative can qualify a record instead of the message.
        // Keep other clauses intact, including an explicit current-input veto.
        let referents = clause.replacing(/(?:这|本|当前)一?条(?:任务|笔记|条目|记录)/, with:" ")
        let here = referents.contains(/(?:这|本|当前)(?:一?[条句轮]|次(?:输入|提问)|问题|消息)|我(?:刚|现在)写的|\b(?:this|(?:the|my) current) (?:message|question|request|note|turn|prompt|input)\b|\bwhat i (?:type|write|wrote) here\b/)
        guard here else { return false }
        // "For this turn alone" is an expiry on attached material.
        // A negated request to rely on a single source is not an order.
        let source = clause.replacing(/\bfor (?:this|the current) turn (?:only|alone)\b/,with:" ")
            .replacing(/\b(?:(?:did not|didn['’]t|never) (?:ask|tell|instruct)|never (?:asked|told|instructed)) you to (?:rely on|focus on|use|consider) this (?:message|question|input) alone\b/,with:" ")
        let onlyThis = /(?:只有|仅有|只能(?:看|读|用)|只(?:发|传|读|看|用))(?:我)?(?:刚刚?|现在)?(?:发|写|提交|输入)?的?(?:本|这)(?:一)?(?:条消息|条|句|次输入)(?:$|就|给模型|作为|当作)/
        if clause.contains(onlyThis), !clause.contains(/(?:和|以及|加上|连同)(?:所选|附件|已有|项目|保存|历史)/) { return true }
        if clause.contains(/(?:唯一(?:的)?(?:来源|材料|资料|依据)|(?:只有|仅有)(?:我)?(?:本|这|当前)|(?:仅|只)(?:能|可)?(?:按|用|从|凭|根据|看|参考|给模型看|传|提交)(?:我)?(?:本|这|当前|我(?:刚|现在)写的)|(?:单独|仅仅?)把(?:本条|这条|当前问题)|(?:以外|之外)的?(?:任何|其他)(?:资料|来源|信息))/) {
            return !clause.contains(/(?:外|以外|之外)(?:也|还)|(?:和|以及|加上)(?:所选|附件|已有|项目|保存|历史)/)
        }
        return source.contains(/\b(?:sole|only|exclusive) (?:source|input|material|evidence)\b|\bis all (?:that )?you (?:may|can|should) (?:use|see|consult)\b|\b(?:only|solely|exclusively) (?:consider|use|consult|read|refer to|look at) (?:the (?:words|text|information|content) (?:in|of) )?(?:this|the current|what i)\b|\b(?:message|question|input|note|prompt|turn) (?:and nothing else|by itself|alone)\b/)
    }

    // Discard a complete write-only clause from the legacy memory veto,
    // not the negation of a compound read/write request.
    private static func onlyRestrictsSaving(_ clause: String) -> Bool {
        clause.wholeMatch(of: /(?:已?保存(?:过)?的?)?(?:项目|长期)?(?:记忆|偏好|事实)(?:本次|这次|这轮)?(?:不要|别|不许|请勿|禁止)(?:改动|更新|修改|删除|更改|覆盖)/) != nil ||
        clause.wholeMatch(of: /(?:请|先|本次|这次|这轮)?(?:别|不要|不能|请勿|不得|禁止)(?:改动|更改|修改|更新|改写|删除|保存|新增|写入)(?:已?保存(?:过)?的?)?(?:项目|长期)?(?:记忆|偏好|事实|新内容)/) != nil ||
        clause.wholeMatch(of: /(?:please )?(?:(?:do not|don['’]t|never) (?:edit|change|update|modify|delete|overwrite|save|store)|skip (?:saving|updating)|leave) (?:the |our |my )?(?:(?:saved|stored|project|long-term) )*(?:memor(?:y|ies)|preferences?|facts?|anything new|a new one)(?: unchanged| this time)?/) != nil &&
            (!clause.contains(/^(?:please )?leave\s/) || clause.hasSuffix(" unchanged"))
    }
}

/// A per-turn ceiling on independent sources, in addition to the
/// existing signed permissions and item fingerprints. Nothing here can
/// mint a search grant, approve a note or open a different conversation.
struct RecallSources: Codable, Equatable, Sendable {
    let chat: Bool
    let facts: Bool
    let instructions: Bool
    let suggestions: Bool

    init(_ rules: RecallDirections, recall: RecallPolicy, isolated: Bool) {
        let usable = !isolated && !rules.currentOnly && recall != .selectedOnly
        // The old scope is conservative for a bare exclusion. Preserve it
        // unless the user separately requests the independent source.
        chat = usable && !rules.excludeChat &&
            (!recall.excludesHistory || (rules.excludeSaved && rules.consultHistory))
        facts = usable && !rules.excludeSaved &&
            (!recall.excludesHistory || (rules.excludeChat && rules.consultFacts))
        instructions = usable && !rules.excludePreferences
        suggestions = !recall.excludesHistory && !rules.prohibitSave && !rules.excludesRecall && usable
    }

    func permits(_ note: ContextNote) -> Bool {
        // A saved excerpt from chat cannot substitute for a withheld turn.
        guard chat || note.source == nil else { return false }
        return note.type == .instruction ? instructions : facts
    }
}

extension TaskBasis {
    var blocksEarlierChat: Bool {
        guard let sourceLimits else { return recall?.excludesHistory == true }
        return !sourceLimits.chat || isolated
    }
}

extension ContextRequest {
    static let localRangeNotice = "Review the exact turns to use, or use only this message."

    // Reuse the real ordinary local pair checks. Never search backwards
    // for an alternative if the immediate predecessor is ineligible.
    func adjacentDigest(in chat: Chat, state: ServerState) -> String? {
        guard let basis, basisVersion == 1, basis.target.provider.isLocal, !basis.approvedCloud,
              basis.lookupScope == .noToolsOrMethods, basis.recall == .excluded,
              let limits = basis.sourceLimits, !limits.chat, !limits.facts, !limits.instructions,
              basis.workspaceRead == nil, basis.reference == nil, basis.attachmentDigest == nil,
              basis.notes.isEmpty, basis.documents.isEmpty, basis.bindings.isEmpty, basis.packages.isEmpty,
              selection == nil, homeResearch == nil, projectWork == nil, handoffDigest == nil,
              editIntent == nil, sensitiveReply == nil, queuedAfter == nil, !permitsSubagents,
              steering.sequence == 0, deviceTurn?.action == nil, deviceTurn?.target == nil,
              deviceTurn?.clarify != true, chat.id == scope.chatID, chat.archivedAt == nil,
              let end = chat.messages.firstIndex(where: { $0.id == origin }), end >= 2 else { return nil }
        let user = chat.messages[end - 2], reply = chat.messages[end - 1]
        guard user.role == .user, reply.role == .assistant, user.attachments?.isEmpty != false,
              HistoryClassification.level(user.text) == .ordinary,
              HistoryClassification.level(reply.text) == .ordinary,
              let prior = state.runs.first(where: { $0.id == reply.id }), prior.matches(user),
              prior.inputMessageID == user.id, state.context.traces[reply.id]?.restricted == false,
              let pair = ChatHistory.LocalPair(prior, user: user, answer: reply, state: state, request: self, slot: 0),
              !pair.derived, pair.updatedUserText == nil, pair.updatedAssistantText == nil,
              state.canReplay(prior, for: self, local: true, candidate: pair),
              state.permitsEcho(reply.id, replayed: [:], legacy: state.excludedLegacyCopies(in: chat))
        else { return nil }
        return try? TaskBasis.fingerprint([user, reply])
    }

    /// A separately reviewed message never authorizes the adapter's
    /// saved facts. A count requires a true interval immediately before
    /// this message. Additive citations may still have recent context.
    func reviewedChatGrant(_ rules: RecallDirections, state: ServerState) throws -> WorkspaceReadBasis? {
        guard rules.excludeSaved, !rules.currentOnly, !rules.projectFactsOnly,
              let selection, !selection.limitedToMessage,
              let sources = selection.workspaceSources, !sources.isEmpty,
              homeResearch == nil, queuedAfter == nil, steering.sequence == 0,
              let chat = state.app.chats.first(where: { $0.id == scope.chatID }),
              let end = chat.messages.firstIndex(where: { $0.id == origin }) else { return nil }
        // A signature proves identity and order. It cannot discharge
        // an unresolved content restriction or turn separate citations
        // into a replacement for the automatic history.
        switch rules.dialogueRange {
        case .needsReview: return nil
        case .unrestricted:
            guard rules.consultHistory, !rules.excludeChat else { return nil }
        case .tail:
            guard selection.reviewedInterval != nil else { return nil }
        }
        if let range = selection.reviewedInterval {
            guard range.chat == chat.id, selection.validIntervalPicks,
                  let start = range.start(in:chat), start + sources.count <= end,
                  try MemoryWorkspaceAdapter().reviewedSources(range, device:deviceID, state:state) == sources
            else { return nil }
            if case .tail(let count) = rules.dialogueRange {
                guard sources.count == 2 * count,
                      start + sources.count == end else { return nil }
            }
        } else {
            var rest = selection
            rest.workspaceSources = nil
            guard rest.compatibleWithMessageOnly, (1...8).contains(sources.count),
                  Set(sources.map(\.id)).count == sources.count,
                  sources.allSatisfy({ $0.intervalOnly == nil && $0.confirmedChatStart == nil }) else { return nil }
        }
        for source in sources {
            guard source.chat == chat.id, source.kind == .message, !source.localOnly,
                  let author = source.messageAuthor,
                  let original = chat.messages[..<end].first(where: { $0.id == source.id }),
                  original.role == author, state.context.forgotten[original.id] == nil else { return nil }
            if author == .assistant {
                guard let trace = state.context.traces[source.id], !trace.restricted,
                      trace.localMemory == nil, trace.sources.allSatisfy({ $0.kind != .memory }) else { return nil }
            }
        }
        return try WorkspaceReadBasis(reviewedMessages: sources, revision: cutoff)
    }

    func permitsMemoryCapture(_ original: String) -> Bool {
        let rules = RecallDirections(original)
        guard basis?.sourceLimits?.suggestions != false, !rules.prohibitSave, !rules.excludesRecall else { return false }
        return !steering.excludesHistory && !steering.entries.contains { RecallDirections($0.text).prohibitSave }
    }

    /// Recovery also sees turns admitted by a different host version. A
    /// matching digest proves identity, not that its old source ceiling
    /// respects this instruction. Never silently refit a wider frozen plan.
    func validateRecall(of original: String, state: ServerState) throws {
        // An independently signed browse is revalidated against the original
        // at admission and on dispatch. Use the same scope of directives
        // when checking the frozen recall here, including after reopen.
        let signedBrowse = basisVersion == 13 && selection?.permitsChatBrowse == true
        let limit = RecallDirections(signedBrowse ? ChatBrowseAccess.sourceInstructions(in: original) : original)
        if let basis, let frozen = basis.sourceLimits, let recall = basis.recall {
            let current = RecallSources(limit, recall: recall, isolated: basis.isolated)
            guard frozen == current else {
                throw StorageError("The approved sources changed. Review the message before sending.")
            }
        }
        let changed = StorageError("Review the message and its sources again before sending.")
        if let digest = basis?.adjacentReplyDigest {
            guard limit.asksForPreviousField(original), TurnOmission(original) == nil,
                  let chat = state.app.chats.first(where: { $0.id == scope.chatID }),
                  adjacentDigest(in: chat, state: state) == digest else { throw changed }
            return
        }
        guard limit.excludesRecall else { return }
        if selection?.workspaceSources?.contains(where: { $0.kind == .message }) == true {
            guard let bound = try reviewedChatGrant(limit, state:state), let basis, basis.approvedCloud,
                  basis.lookupScope == .noDiscovery, basis.recall == .excluded,
                  basis.sourceLimits == RecallSources(limit, recall:.excluded, isolated:false),
                  basis.reference == nil, basis.notes.isEmpty, basis.bindings.isEmpty, basis.packages.isEmpty,
                  basis.attachmentDigest == nil, basis.documents.isEmpty, basis.operationGrants?.isEmpty != false,
                  let frozen = basis.workspaceRead,
                  try TaskBasis.fingerprint(frozen) == TaskBasis.fingerprint(bound)
            else { throw changed }
            return
        }
        guard let basis, basis.recall?.excludesHistory == true,
              basis.reference == nil,
              basis.workspaceRead?.frozen(for: MemoryWorkspaceAdapter()) == nil,
              selection?.workspaceSources?.contains(where: { $0.kind == .message || $0.kind == .memory }) != true,
              basis.notes.keys.allSatisfy({ key in
                  guard let id = UUID(uuidString: key),
                        let note = state.context.notes[id] else { return false }
                  if limit.projectFactsOnly && note.scope != scope.projectID.map(ContextScope.project) { return false }
                  if let limits = basis.sourceLimits { return limits.permits(note) }
                  return !limit.excludePreferences && note.type == .instruction && note.source == nil
              }) else { throw changed }
        if limit.requiresRange && basis.lookupScope != .messageOnly { throw changed }
        if limit.exclusiveRecall {
            guard basis.workspaceRead == nil, basis.bindings.isEmpty, basis.packages.isEmpty,
                  basis.attachmentDigest == nil, basis.documents.isEmpty,
                  basis.operationGrants?.isEmpty != false else { throw changed }
        }
        if limit.currentOnly {
            guard basis.lookupScope == .messageOnly, basis.notes.isEmpty, basis.workspaceRead == nil,
                  basis.bindings.isEmpty, basis.attachmentDigest == nil, basis.documents.isEmpty,
                  basis.operationGrants?.isEmpty != false else { throw changed }
        }
    }
}
