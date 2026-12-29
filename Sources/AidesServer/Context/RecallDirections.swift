import AidesCore
import Foundation

/// A restriction on a source can narrow a turn, never select a source.
/// The catalog, history, and existing per-passage vetoes still decide what
/// is eligible. In particular, a write prohibition grants no read access.
struct RecallDirections {
    private(set) var currentOnly = false
    private(set) var excludeChat = false
    private(set) var excludeSaved = false
    private(set) var prohibitSave = false
    private(set) var consultHistory = false
    private(set) var consultFacts = false
    private(set) var excludePreferences = false
    private(set) var readClauses = [String]()
    private(set) var hasOutputScope = false

    var excludesRecall: Bool { currentOnly || excludeChat || excludeSaved }

    var requestsIndependentSource: Bool {
        !currentOnly && excludeChat != excludeSaved &&
            (excludeChat ? consultFacts : consultHistory)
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
            .replacingOccurrences(of: #"((?:已保存的|保存的)?(?:项目|长期)?(?:记忆|偏好|事实)|聊天(?:记录|历史)|上文|前文),\s*(?=(?:请|这次|本轮|本次|先){0,2}(?:不要|别|勿|不能|禁止|不许|不准|不用|不看|不读))"#, with: "$1", options: .regularExpression)
            .replacing(/\b(?:and|but) (?=(?:skip|ignore|exclude|do not|never|don['’]t|use|read|consult)\b)/,with:";")
        // Repeated pasted rows cannot change a clause-local veto. Keep
        // the read clauses in order, even when evaluating them only once.
        var evaluated = [String: Bool]()
        for part in plain.split(whereSeparator: { "。！？；，,;!?.\n".contains($0) }) {
            let clause = String(part).trimmingCharacters(in: .whitespaces)
            guard !clause.isEmpty else { continue }
            if let read = evaluated[clause] {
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
            let chat = direct.contains(/(?:前文|上文|聊天历史|聊天记录|对话记录|(?:前面?|上|最近)[一二两三四五六七八九十0-9]+轮(?:问答|对话|聊天)|(?:先前|前面|之前|以前|上次|过去|此前|早先)(?:的|聊过?的)?(?:内容|消息|聊天|对话|问答|记录|几轮)|\b(?:(?:earlier|prior|previous|past|preceding|old|last (?:one|two|three|four|five|six|\d+)) (?:chat|conversation|message|exchange|turn)s?|(?:conversation|chat) (?:history|log)|conversation so far)\b)/)
            let saved = direct.contains(/记忆|(?:已?保存(?:的|过的?)?|存储的|长期)(?:项目)?(?:偏好|事实|资料)|\b(?:memor(?:y|ies)|(?:saved|stored) (?:project )?(?:preferences?|facts?|notes?))\b/)
            guard chat || saved else { continue }

            // A restriction on sending a source applies even when nothing
            // forbids reading it locally. Do not conflate a prohibition on
            // release with a direction about the layout of a result.
            let staysHere = direct.contains(/(?:禁止|不能|不许|不可|不得)(?:离开|离机|外发|出境)|(?:只能|只许|必须)?留在(?:这|本)|\b(?:off[- ]limits|must (?:remain|stay)|(?:may|must|can) not leave|cannot leave|keep .+ on this|none of .+ (?:may|can|should) leave)\b/)
            let noRead = direct.contains(/(?:禁(?:止|用)|不能|不许|不准|不可以|不可|不要|不得|请勿|别|一律不)(?:再)?(?:参考|查|读|看|使用|用|取|调取|翻|检索|传|交|发|带|将|把)|(?:排除|忽略)(?:在|掉)?|(?:这次|本次|本轮|这轮|暂时|先|都|一律)?不(?:再)?(?:读|查|取用|参考|翻看|看|使用)|\b(?:exclude|skip|disregard|without|ignore|no (?:conversation|chat|earlier|prior|past|previous)|(?:keep|leave) .+ out of|(?:do not|don['’]t|never) (?:look|read|search|retrieve|check|consult|include|send|forward|pass|share|use|rely|access))\b/)
            let withheld = direct.contains(/(?:请)?(?:先)?放一边|不用(?:再)?(?:读|查|看|使用)|\b(?:leaving|keeping) .+ out of\b|^not (?:our |the |my )?/)
            guard staysHere || noRead || withheld else {
                // Preserve a separately requested source only on a direct
                // instruction to consult it. Neither a mention, a contrast
                // inside a quotation nor a negative is an affirmative read.
                if chat != saved && Self.consult(direct) {
                    if chat { consultHistory = true }
                    if saved { consultFacts = true }
                }
                continue
            }
            // A scoped veto (a specific turn or topic) must continue
            // through TurnOmission, not silently discard unrelated turns.
            if chat && !direct.contains(/(?:里|中)(?:有关|关于|提到|提及)|(?:里|中)?(?:所述|提[到及])的(?!全部|任何|所有)|\b(?:about|regarding|containing)\b/) {
                excludeChat = true
            }
            if saved {
                excludeSaved = true
                if direct.contains(/偏好|\bpreferences?\b/) { excludePreferences = true }
            }
        }
    }

    private static func consult(_ text: String) -> Bool {
        guard !text.contains(/\u{fffc}|[不没无别禁勿]|(?:如果|假如|是否|除了)|\b(?:if|unless|not|no|without|except|never|don['’]t|refuse)\b/) else { return false }
        return text.contains(/^(?:请|这次|本轮|本次|但)?(?:只|仅|可以|可|允许|只允许|准许)?(?:参考|读取?|翻|查看|看|用|使用|查阅|查一下|查(?=之前的聊天记录|聊天记录|项目记忆|前文|上文)|保留|以)|(?:准许使用|可用|为准|作依据)$|^(?:please )?(?:(?:you|we) (?:can|may) )?(?:use|read|consult|check|look up|base this on)\b|\b(?:is|are) allowed$/)
    }

    private static func exclusiveSource(_ clause: String) -> Bool {
        guard !clause.contains(/(?:不要|别|不必|无需|不应|不只是|并非|不是)(?:再)?(?:把|将|只|仅|限)|\b(?:do not|don['’]t|never|not) (?:limit|restrict|confine|treat|only|just|use only)\b/) else { return false }
        if clause.wholeMatch(of: /(?:please )?(?:use |read |send )?(?:only (?:this|the current) (?:message|question|input|prompt)|(?:this|the current) (?:message|question|input|prompt) only)/) != nil { return true }
        let here = clause.contains(/(?:这|本|当前)(?:一?[条句轮]|次(?:输入|提问)|问题|消息)|我(?:刚|现在)写的|\b(?:this|(?:the|my) current) (?:message|question|request|note|turn|prompt|input)\b|\bwhat i (?:type|write|wrote) here\b/)
        guard here else { return false }
        // "For this turn alone" is an expiry on attached material.
        // A negated request to rely on a single source is not an order.
        let source = clause.replacing(/\bfor (?:this|the current) turn (?:only|alone)\b/,with:" ")
            .replacing(/\b(?:(?:did not|didn['’]t|never) (?:ask|tell|instruct)|never (?:asked|told|instructed)) you to (?:rely on|focus on|use|consider) this (?:message|question|input) alone\b/,with:" ")
        if clause.contains(/(?:唯一(?:的)?(?:来源|材料|资料|依据)|(?:只有|仅有)(?:我)?(?:本|这|当前)|(?:仅|只)(?:能|可)?(?:按|用|从|凭|根据|看|参考|给模型看|传|提交)(?:我)?(?:本|这|当前|我(?:刚|现在)写的)|(?:单独|仅仅?)把(?:本条|这条|当前问题)|(?:以外|之外)的?(?:任何|其他)(?:资料|来源|信息))/) {
            return !clause.contains(/(?:外|以外|之外)(?:也|还)|(?:和|以及|加上)(?:所选|附件|已有|项目|保存|历史)/)
        }
        return source.contains(/\b(?:sole|only|exclusive) (?:source|input|material|evidence)\b|\bis all (?:that )?you (?:may|can|should) (?:use|see|consult)\b|\b(?:only|solely|exclusively) (?:consider|use|consult|read|refer to|look at) (?:the (?:words|text|information|content) (?:in|of) )?(?:this|the current|what i)\b|\b(?:message|question|input|note|prompt|turn) (?:and nothing else|by itself|alone)\b/)
    }

    // Discard a complete write-only clause from the legacy memory veto,
    // not the negation of a compound read/write request.
    private static func onlyRestrictsSaving(_ clause: String) -> Bool {
        clause.wholeMatch(of: /(?:已?保存(?:过)?的?)?(?:项目|长期)?(?:记忆|偏好|事实)(?:本次|这次|这轮)?(?:不要|别|不许|请勿|禁止)(?:改动|更新|修改|删除|更改|覆盖)/) != nil ||
        clause.wholeMatch(of: /(?:请|先|本次|这次|这轮)?(?:别|不要|不能|请勿|不得|禁止)(?:更改|修改|更新|改写|删除|保存|新增|写入)(?:已?保存(?:过)?的?)?(?:项目|长期)?(?:记忆|偏好|事实|新内容)/) != nil ||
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
    func permitsMemoryCapture(_ original: String) -> Bool {
        let rules = RecallDirections(original)
        guard basis?.sourceLimits?.suggestions != false, !rules.prohibitSave, !rules.excludesRecall else { return false }
        return !steering.excludesHistory && !steering.entries.contains { RecallDirections($0.text).prohibitSave }
    }

    /// Recovery also sees turns admitted by a different host version. A
    /// matching digest proves identity, not that its old source ceiling
    /// respects this instruction. Never silently refit a wider frozen plan.
    func validateRecall(of original: String, state: ServerState) throws {
        let limit = RecallDirections(original)
        if let basis, let frozen = basis.sourceLimits, let recall = basis.recall {
            let current = RecallSources(limit, recall: recall, isolated: basis.isolated)
            guard frozen == current else {
                throw StorageError("The approved sources changed. Review the message before sending.")
            }
        }
        guard limit.excludesRecall else { return }
        let changed = StorageError("Review the message and its sources again before sending.")
        guard let basis, basis.recall?.excludesHistory == true,
              basis.reference == nil,
              basis.workspaceRead?.frozen(for: MemoryWorkspaceAdapter()) == nil,
              selection?.workspaceSources?.contains(where: { $0.kind == .message || $0.kind == .memory }) != true,
              basis.notes.keys.allSatisfy({ key in
                  guard let id = UUID(uuidString: key),
                        let note = state.context.notes[id] else { return false }
                  if let limits = basis.sourceLimits { return limits.permits(note) }
                  return !limit.excludePreferences && note.type == .instruction && note.source == nil
              }) else { throw changed }
        if limit.currentOnly {
            guard basis.lookupScope == .messageOnly, basis.notes.isEmpty, basis.workspaceRead == nil,
                  basis.bindings.isEmpty, basis.attachmentDigest == nil, basis.documents.isEmpty,
                  basis.operationGrants?.isEmpty != false else { throw changed }
        }
    }
}
