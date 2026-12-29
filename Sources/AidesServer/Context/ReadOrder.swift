import Foundation

/// Ordering is an independent restriction on reading. A binding, title, or
/// model-proposed selector cannot resolve a decision reserved to the user.
enum ReadOrder {
    /// A question about who asked or said something requires conversation
    /// evidence. A current row cannot prove a past speech act. Test the
    /// outer request only, so a title is not interpreted as a command.
    static func asksAboutSpeech(_ direct: String) -> Bool {
        if direct.contains(/\b(?:did|have|had) (?:i|we|you) (?:(?:already|ever|previously|just) )?(?:ask(?:ed)?|mention(?:ed)?|request(?:ed)?|say|said|discuss(?:ed)?)\b/.ignoresCase()) { return true }
        // A declarative background sentence is not itself a history query.
        return direct.contains(/(?:我(?:们)?|你)(?:本人)?(?:以前|之前|刚才|曾经|曾|已经|上次|是不是|有没有|是否|有无|有)?(?:向你|跟你|对你)?(?:问|询问|提到|说|提起|要求|咨询|提及)过(?:你)?(?:没有|吗|么|没|[？?])/) ||
            direct.contains(/(?:我(?:们)?|你)(?:有没有|是否|是不是)(?:问|询问|说|提到)过/)
    }

    /// A past question is not a grant. A second independent read may
    /// refer to the same named subject and field. Extract the unmodified
    /// subject from the original to avoid treating a repetition count in
    /// the action as a requested page size. Require both complete clauses.
    static func currentField(in raw: String, operations: [ComponentContextRead]) -> RecordRestriction? {
        guard raw.utf8.count <= 768, !raw.contains("\u{fffc}"),
              let title = raw.range(of:RecallPolicy.quotePattern,options:.regularExpression) else { return nil }
        let noun = raw[..<title.lowerBound].trimmingCharacters(in:.whitespaces)
        let eligible = operations.filter {
            $0.explicit && $0.localListNoun == noun && ReadConditions.pagedList($0)
        }
        guard eligible.count == 1, let owner = eligible.first,
              owner.effects == "read", !owner.mutatingAction, owner.revision != nil else { return nil }
        let suffix = raw[title.upperBound...].trimmingCharacters(in:.whitespaces)
        guard suffix.hasPrefix("的") else { return nil }
        let fieldAndAction = suffix.dropFirst().trimmingCharacters(in:.whitespaces)
        let labels = owner.localListFields.filter { !$0.isEmpty && fieldAndAction.hasPrefix($0) }
        guard labels.count == 1, let label = labels.first, let column = owner.projectionKey(label),
              let split = raw[title.upperBound...].range(of:label) else { return nil }
        let rest = raw[split.upperBound...].trimmingCharacters(in:.whitespacesAndNewlines)
        guard let clauses = rest.wholeMatch(of: /(?:我(?:之前|以前|上次)?问过(?:你)?(?:没有|吗|么)?[？?]|我(?:记不清|记不住|忘记)了[，,。])\s*(.+)/),
              let read = clauses.1.wholeMatch(of: /(?:请|麻烦你)?(?:现在|这次|此刻)?(?:请|帮我)?再?(?:查[询看]?|核对|读取?|看)(?:一下|一次)?(?:当前|最新|现在)?的?(\p{script=Han}{0,24})[。！.!]?/),
              read.1.isEmpty || read.1 == label else { return nil }
        if asksAboutSpeech(rest) {
            // “Check again” alone may mean checking the conversation.
            guard read.1 == label, clauses.1.contains(/(?:现在|此刻|当前|最新)/) else { return nil }
        }
        let subject = String(raw[..<split.upperBound])
        guard let row = RecordRestriction(subject, direct:RecallPolicy.direct(subject), operations:operations, cloudLists:true),
              row.singleTitleField == column, row.target == owner.location else { return nil }
        return row
    }

    private static let read = #"\b(?:look(?:ing)?(?:\s*up)?|check(?:ing)?|read(?:ing)?|open(?:ing)?|fetch(?:ing)?|access(?:ing)?|search(?:ing)?|retriev(?:e|ing)|inspect(?:ing)?|query(?:ing)?|us(?:e|ing) (?:a |the )?tools?)\b"#
    private static let inspect = #"(?:查[询看]?|检索|搜(?:索)?|读(?:取)?|打开|访问|核对|看)"#
    private static let decision = #"\b(?:ask|wait|choos(?:e|ing)|pick|select|decide|confirm|approve|permission|go-ahead|approval|confirmation|(?:check|clarify)\s+with\s+(?:me|us))\b"#
    private static let consult = #"(?:问我|问清|等我|让我|(?:跟|向|和)我确认|确认我|我(?:来)?(?:选|确认|批准|同意|点头))"#

    // Identify the action governed by a complete "before" condition.
    // The object may only refer back to the record. A named object, a
    // choice, a second verb or a qualification must stay in the request.
    private enum Approval {
        case read, mutation, unresolved

        // Extract the operation from the consent clause. A restriction
        // on an *unknown* or coordinated operation is never detached.
        // The remainder may refer to the record, but cannot select it.
        static func governed(_ raw: Substring) -> Self {
            let operation = raw.trimmingCharacters(in:.whitespaces)
                .replacing(/^(?:you |(?:你|帮我))/, with:"")
                .replacing(/(?: (?:it|anything|(?:this|the) (?:record|entry|row))|它|这(?:条|个)(?:记录|条目|数据)?|里面的内容)$/,with:"")
            if operation.wholeMatch(of: /(?:(?:make|making) (?:any )?)?(?:edits?|changes?|modifications?|writes?|updates?|deletions?)|editing|changing|modifying|writing|updating|deleting|saving|save|modify|delete|create|creating|改|修改|更改|改动|编辑|写入|删除|更新|保存|新建|动/) != nil { return .mutation }
            if operation.wholeMatch(of: /(?:check|read|open|access)(?:ing)?|look(?:ing)?(?: it)? up|查[询看阅]?|看|读[取]?|检索|打开|访问|核对/) != nil { return .read }
            return .unresolved
        }

        private static func condition(_ clause: String) -> Self? {
            // The action may be before or after the user's decision.
            if let m = clause.wholeMatch(of: /(?:请)?(?:先)?(?:问过我|征得我同意|等我点头)(?:以后|之后)?再(.+)/) {
                return governed(m.1)
            }
            // Determiners qualify the action as a whole. Only a single
            // complete write can be separated from a read. A delivery
            // condition stays in the request for the usual action checks.
            if let m = clause.wholeMatch(of: /(?:(?:any|all|each|every) )?(.+?) (?:needs?|requires?) (?:(?:my|our) (?:permission|approval|consent|confirmation|go-ahead|nod)|(?:a |an )?(?:nod|go-ahead|approval|permission|consent) from (?:me|us))/) {
                if m.1.wholeMatch(of: /(?:sending|sharing|publishing) (?:it|a copy|the result)/) != nil { return nil }
                return governed(m.1)
            }
            if let m = clause.wholeMatch(of: /(?:请)?先(?:跟我|与我|和我|向我)(?:核对|确认)(?:了)?再(.+)|(?:若|如果|要)(.+?)(?:的话)?[，,](?:请)?先问我(?:一下|一声)?|(.+?)(?:也)?(?:得|必须|要)(?:先)?等我(?:点头|同意|确认|批准)/),
               let verb = m.1 ?? m.2 ?? m.3 { return governed(verb) }
            if let m = clause.wholeMatch(of: /我(?:还|尚)?没(?:有)?(?:同意|允许|批准)你([^，,]+)(?:[，,](?:只许|只能|只准)(?:读|查|看|查看|读取))?/) {
                return governed(m.1)
            }
            if let m = clause.wholeMatch(of: /if (?:you |we )(?:need|want|have) to ([^,]+), (?:please )?(?:ask|check with) (?:me|us)(?: first)?|(?:hold off on|wait before) (.+?) until (?:i|we) (?:say yes|approve|confirm|agree)/),
               let verb = m.1 ?? m.2 { return governed(verb) }
            if let m = clause.wholeMatch(of: /(?:you (?:may|can) (?:read|check)(?: it)?(?: now)?,? but )?wait for (?:my|our) (?:approval|permission|consent|go-ahead|confirmation) to (.+)/) {
                return governed(m.1)
            }
            return nil
        }

        init?(_ text: String) {
            guard text.utf8.count <= 384 else { return nil }
            let clause = text.trimmingCharacters(in:.whitespaces)
            if !clause.contains("前"), let gate = Self.condition(clause) { self = gate; return }
            // A topicalized action has the same effect as a "before"
            // clause. Consume the whole action, so mixed instructions
            // and a qualification on the read itself cannot be detached.
            if let topic = clause.wholeMatch(of: /for (.+?), (?:please )?(?:wait for|get|obtain) (?:my|our) (?:approval|permission|consent|confirmation)/) {
                self = topic.1.wholeMatch(of: /(?:any )?(?:edits?|changes?|modifications?|writes?|updates?|deletions?)/) != nil ? .mutation : .unresolved
                return
            }
            if let topic = clause.wholeMatch(of: /(?:要|涉及)(.+?)(?:的话)?[，,]?(?:请|得|必须)?(?:先)?等我(?:明确)?(?:同意|批准|许可|确认|说好)/) {
                self = topic.1.wholeMatch(of: /(?:动笔)?(?:改|改动|修改|编辑|删除|更新|保存)/) != nil ? .mutation : .unresolved
                return
            }
            guard clause.contains("before") || clause.contains("前") else { return nil }
            if clause.contains("前") {
                guard let split = clause.firstIndex(of:"前") else { return nil }
                let condition = clause[clause.index(after:split)...]
                guard condition.wholeMatch(of:
                    /[，,]?\s*(?:请|必须|需要|要|得|记得)?先?(?:问我|征求我的意见|我(?:得|要|必须)?先(?:批准|确认|同意)|(?:等|征得|征求|得到|获得)我(?:的)?(?:明确)?(?:同意|许可|批准|确认))/) != nil else { return nil }
                let subject = clause[..<split]
                let operation = subject.replacing(/之$/,with:"").replacing(/^(?:请)?在/,with:"")
                self = Self.governed(operation[...])
                return
            }
            let before = "before "
            guard let split = clause.range(of:before) else { return nil }
            let operation: Substring, condition: Substring
            if split.lowerBound == clause.startIndex {
                let body = clause[split.upperBound...]
                guard let comma = body.firstIndex(of:",") else { return nil }
                operation = body[..<comma]
                condition = body[body.index(after:comma)...]
            } else {
                operation = clause[split.upperBound...]
                condition = clause[..<split.lowerBound]
            }
            guard condition.trimmingCharacters(in:.whitespaces).wholeMatch(of:
                /(?:please )?(?:(?:ask|(?:ask|check with) (?:me|us)(?: first)?|let (?:me|us) know)|(?:get|obtain|ask for|wait for) (?:my|our) (?:permission|consent|approval|confirmation|ok|go-ahead))/) != nil else { return nil }
            self = Self.governed(operation)
        }
    }

    // A prerequisite belongs to an action. A user may state it separately,
    // before or after the query. A precondition on writing has a different
    // object, and a question about the result comes after the evidence.
    private static func needsUserInput(_ sentence: String) -> Bool {
        let clause = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let reading = clause.range(of:read, options:.regularExpression) != nil ||
            clause.range(of:inspect, options:.regularExpression) != nil ||
            clause.contains(/\b(?:lookup|retrieval|inspection|search)\b/)
        let laterAction = clause.contains(/\b(?:send|publish|edit|pay|delet|writ|chang|sav|updat|shar|post|order|purchas)(?:e|ing|es)?\b|发送|转发|写入|保存|付款|发布|下单|删|改动|修改/)
        let actor = clause.replacing(/(?:帮|替)我(?:们)?确认/, with:"")
        let permission = actor.contains(/\b(?:my|our|user)(?:['’]s)?\s+(?:consent|permission|approval|go[- ]ahead|okay|ok|authorization|confirmation)\b|(?:我(?:们)?的?|本人)(?:明确)?(?:同意|许可|批准|允许|授权|确认|点头|说可以|答应)/)
        let selection = actor.contains(/\b(?:i|we)(?: have|['’]ve)?\s+(?:pick|choos|chos|select|confirm|approv|consent|decid)(?:e|en|ed)?\b|我(?:们)?(?:来|先)?(?:选|挑|决定|确定)/)
        let userAction = selection || permission
        guard userAction else { return false }
        // A numeric row prefix orders records, not actions. Remove only
        // that 前 from the timing view. The actual limit and every other
        // prerequisite still apply to the unmodified request.
        let timing = clause.replacing(/前(?=\s*[0-9零一二两三四五六七八九十百]+\s*[行条笔项份个])/, with: "")
        let required = timing.contains(/\b(?:needs?|needed|requires?|required|necessary|must|subject to|pending|without|until|unless|wait|before|first|prior|after|once|only)\b|等|待|先|须|得|需要|要求|才|前|后|经|允许|未经|没有/)
        guard required else { return false }
        if laterAction && !selection {
            guard reading else { return false }
            // Do not transfer a separately stated write condition to the
            // earlier read. Also retain any independent read restriction.
            let parts = clause.split { ",，;；".contains($0) }
            if parts.count > 1 { return parts.contains { needsUserInput(String($0)) } }
        }
        // An explicit completed read may be followed by a request for
        // permission for a separate step. Never use that permission to read.
        if reading, !selection,
           let after = clause.firstMatch(of: /^(?:after|once)\s+[^,]+,|^(?:先)?(?:查|看|核对|读)完(?:之后|以后|后)?[，,]/),
           clause[after.range.upperBound...].contains(/^\s*(?:ask|then ask|再问|然后问)/),
           !clause[after.range.upperBound...].contains(/\b(?:before|until|unless)\b|才(?:能|可)|之前/) {
            return false
        }
        return true
    }

    // A selected guide can contain instructions for both reading and
    // changing records. Narrow an existing hold only when the entire
    // condition has one explicit mutation as its object. A second hold,
    // a coordinated action or an unspecified object remains a veto.
    static func guideRequiresConfirmation(_ text: String, condition: String, singleRead: Bool) -> Bool {
        guard let restriction = try? NSRegularExpression(pattern: condition, options: .caseInsensitive) else { return true }
        let total = restriction.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        guard total > 0 else { return false }
        guard singleRead else { return true }
        var accounted = 0
        for sentence in text.split(whereSeparator: { ".!?。！？;；".contains($0) }) {
            let clause = sentence.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let match = restriction.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause))
            else { continue }
            guard let hold = Range(match.range, in: clause), hold.lowerBound == clause.startIndex else { return true }
            accounted += 1
            let action = clause[hold.upperBound...].trimmingCharacters(in: .whitespaces)
            if action.wholeMatch(of: /(?:before (?:editing|changing|deleting|updating|saving)|,?\s*(?:edit|change|delete|update|save)) (?:the )?(?:records?|entries|rows?)/) != nil ||
               action.wholeMatch(of: /[，,]?再?(?:编辑|修改|删除|更新|保存)(?:记录|条目|数据行)/) != nil { continue }
            return true
        }
        // A delimiter may itself be part of an unsatisfied prerequisite.
        return accounted != total
    }

    // The object of "before" matters. Waiting before changing a record
    // does not postpone an independent request to inspect it.
    // In a comma splice only the trailing clause may be an independent
    // condition on writing. Keep every part of the original read, including
    // its own preconditions. Never split a quoted title or an action list.
    private static func beforeWriteCondition(_ sentence: String) -> String? {
        guard sentence.utf8.count <= 768,
              let cut = sentence.firstIndex(where: { "，,".contains($0) }) else { return nil }
        let left = sentence[..<cut].trimmingCharacters(in:.whitespaces)
        let right = sentence[sentence.index(after:cut)...]
            .trimmingCharacters(in:.whitespacesAndNewlines.union(.init(charactersIn:"。.!！")))
        guard !left.isEmpty, !right.contains(where:{ "，,;；。.!！?？".contains($0) }),
              !left.contains(where:{ "。.!！？?;；".contains($0) }),
              Approval(right.lowercased()) == .mutation else { return nil }
        return left
    }

    static func pending(_ direct: String) -> Bool {
        let text = direct.lowercased()
        for part in text.split(whereSeparator: { ".!?。！？;；".contains($0) }) {
            // In the object of a read, an already selected list is a
            // relative clause. A subsequent read does not turn that
            // modifier into a pending choice. Preserve “wait for me”.
            let clause = (beforeWriteCondition(String(part)) ?? String(part)).replacingOccurrences(
                of: #"(\#(inspect)\s*)我(?:们)?(?:已(?:经)?)?选中的"#, with: "$1所选的", options: .regularExpression)
            // Never let a generic "wait" in a proven mutation condition
            // defer a separate read. Other clauses still get their own veto.
            if let approval = Approval(clause) {
                if approval == .mutation { continue }
                return true
            }
            // A full permission clause has a proven object. Use the same
            // proof here and at extraction, rather than asking the generic
            // verb heuristic to recognize every nominal form a second time.
            if readOnlyPolicy(clause) { continue }
            if needsUserInput(clause) { return true }
            func found(_ pattern: String) -> Bool {
                clause.range(of:pattern,options:.regularExpression) != nil
            }
            if found(#"^\s*(?:please\s+)?hold off\s*$"#) { return true }
            // An uncertainty fallback leaves the existing checks for a
            // unique source, method, prerequisites and parameters intact.
            // A separate instruction to wait always wins.
            if clause.wholeMatch(of: /\s*(?:please )?ask(?: me)? first if (?:in doubt|(?:you are )?(?:unsure|uncertain))\s*/) != nil {
                continue
            }
            if let user = clause.range(of:decision, options:.regularExpression) {
                if found(#"\bbefore\s+(?:you\s+)?(?:start(?:ing)?\s+)?"# + read) { return true }
                let remainder = String(clause[user.upperBound...])
                if remainder.range(of:#"\bthen\s+"# + read,options:.regularExpression) != nil { return true }
                if found(#"^\s*(?:please\s+)?(?:wait\s+for\s+(?:me|us|my|our)\b|first[,\s]+\#(decision))"#) ||
                   (found(#"^\s*(?:please\s+)?\#(decision)"#) && remainder.contains(/\bfirst\b/)) { return true }
                if found(read + #".{0,96}\b(?:until|after)\s+(?:i|we|my|our)\b"#) { return true }
            }
            if let user = clause.range(of:consult, options:.regularExpression) {
                let remainder = String(clause[user.upperBound...])
                if remainder.range(of:#"(?:再|才(?:能|可以)?)(?:动手|去|来|进行)?"# + inspect,
                                   options:.regularExpression) != nil { return true }
                if found(inspect + #"[^，,；;\n]{0,96}(?:之前|前[，,\s]|前先)"#) { return true }
                if found(#"^\s*(?:请)?(?:先|等|待)\#(consult)"#) { return true }
            }
        }
        return false
    }

    /// A statement of the speaker's own activity supplies no operands.
    /// Accept bounded purpose phrases only. In particular, a named list,
    /// an arbitrary object, a condition or a quotation cannot be removed.
    private static func purpose(_ text: String) -> Bool {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if phrase.wholeMatch(of: /(?:i|we) (?:owe (?:the|my|our) (?:team|group|manager) (?:an update|a reply|a report)|need (?:it|this) for (?:a|the|my|our) (?:meeting|report|review|check-in)|want to avoid (?:adding |creating )?a duplicate)/) != nil { return true }
        if phrase.wholeMatch(of: /(?:i am|i['’]m|we are|we['’]re) (?:sorting out|preparing|organizing|planning) (?:for )?(?:a|an|the|my|our|(?:today|tomorrow)['’]s) (?:work|schedule|report|meeting)/) != nil { return true }
        return phrase.wholeMatch(of: /(?:我|我们)?(?:(?:要|得|需要)给(?:同事|团队|经理)回个?话|在(?:准备|找|整理)(?:会议|汇报|工作)(?:材料|资料)|(?:今天|明天|明早)?(?:排|安排)(?:工作|日程)时(?:需)?要用|(?:想避免|怕)重复(?:记|添加|创建))/) != nil
    }

    /// A salutation or delivery constraint is not an operand. Consume
    /// a whole sentence, never a keyword inside a second instruction.
    /// In particular a quoted title, a name, a condition or a question
    /// cannot be disposed of here. The caller still requires a single
    /// resolved, explicitly selected, read-only field or existence proof.
    private static func surroundingClause(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { "？?".contains($0) }),
              RecallPolicy.direct(text) == text else { return false }
        let phrase = text.trimmingCharacters(in:CharacterSet(charactersIn: ".!。！;；，,")).lowercased()
        if purpose(phrase) || readOnlyPolicy(text) { return true }
        if phrase.wholeMatch(of: /(?:劳驾|谢谢|多谢|麻烦了|辛苦了|thanks|thank you|please help)(?:你| so much)?/) != nil { return true }
        // Output length and explanation, with no destination or selector.
        if phrase.wholeMatch(of: /(?:(?:请)?(?:简短|简洁|简单|用一句话)(?:回答|回复|说)(?:即可|就好|就行)?|(?:不必|不用|无需)(?:解释|说明)(?:过程|步骤)|(?:please )?(?:(?:reply|answer|respond) (?:briefly|in one sentence)|keep it (?:brief|short)|no need to explain (?:the steps|how you did it)))/) != nil {
            return true
        }
        // A field-only read cannot send a notification or inspect other rows.
        return phrase.wholeMatch(of: /(?:先)?(?:不必|不用|无需|不要|别)(?:发(?:送)?通知|(?:查|看|翻|读取|查看)其他记录)|(?:please )?(?:(?:do not|don['’]t|never) send (?:a |any )?notifications?|leave (?:the )?other records alone)/) != nil
    }

    // Resolve one complete policy sentence separately from a lookup.
    // A policy has no record, source or field slots and cannot supply the
    // request itself. The caller checks pending choices before this split
    // and accepts only a singly bound, read-only operation afterwards.
    static func independentRead(_ raw: String) -> String? {
        if let question = beforeWriteCondition(raw) { return question }
        if let first = beforeFollowUp(raw) { return first }
        guard raw.utf8.count <= 768 else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stops = ".!?。！？;；\n"
        var clauses = [String]()
        var start = text.startIndex
        for index in text.indices where stops.contains(text[index]) {
            let next = text.index(after:index)
            let part = text[start..<next].trimmingCharacters(in:.whitespacesAndNewlines)
            if !part.isEmpty { clauses.append(part) }
            start = next
        }
        if start < text.endIndex { clauses.append(String(text[start...])) }
        guard (1...4).contains(clauses.count) else { return nil }
        let remaining = clauses.filter { !surroundingClause($0) }
        guard remaining.count == 1, let body = remaining.first else { return nil }
        // Only an initial courtesy/purpose before the first comma can
        // detach. A later qualifier must be proved by the field parser.
        if let cut = body.firstIndex(where: { ",，".contains($0) }),
           surroundingClause(String(body[..<cut])) {
            let command = body[body.index(after:cut)...].trimmingCharacters(in:.whitespaces)
            return command.isEmpty ? nil : command
        }
        return clauses.count > 1 ? body : nil
    }

    private static func readOnlyPolicy(_ raw: String) -> Bool {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!。！;；"))).lowercased()
        guard !line.isEmpty, line == RecallPolicy.direct(line),
              !raw.contains(where: { "?？".contains($0) }) else { return false }
        // A delivery instruction may limit output to the result of
        // the read. It cannot contribute a table, literal or new field.
        if let m = line.wholeMatch(of: /(?:just|only) tell (?:me|us) what you find, no (.+?)(?: please)?|只告诉我(?:查到|看到|读到)的(?:内容|结果)[，,](?:不要|别)(.+)/),
           let action = m.1 ?? m.2 { return Approval.governed(action) == .mutation }
        if let approval = Approval(line) { return approval == .mutation }
        let change = #"(?:edit|change|modify|write|update|delete)"#
        let mutation = #"(?:edits?|changes?|modifications?|writes?|updates?|deletions?)"#
        // A pause after a completed read confers no right to take a
        // further step. This view is used only to recognise one policy
        // around an independently authorized, exact field question.
        let after = #"(?:after (?:the )?(?:lookup|read|check)|once you(?: have|['’]ve) (?:read|checked) it)"#
        let permission = #"(?:you (?:may|can|have permission to)|i(?: am|['’]m) ok with you)"#
        let rules = [
            #"\#(after),? (?:pause and |stop and )?wait for (?:me|us)"#,
            #"\#(permission) (?:read|check|reading|checking)(?: it)?(?: now| only)?(?:,? but (?:don['’]t|do not) \#(change)(?: it)?)?"#,
            #"i (?:approve|allow) (?:viewing|reading),? but (?:ask|check with) me (?:first )?(?:about|before) \#(mutation)"#,
            #"(?:我|我们)(?:允许|同意)(?:查看|浏览|读取)[，,]?但(?:修改|改动|编辑|删除)(?:要|必须)(?:先)?等我(?:明确)?(?:确认|同意|批准)"#,
            #"no (?:record |row |entry )?\#(mutation)(?: this time)?"#,
            #"(?:查|看|读|核对)完(?:了|以后|之后)?(?:就|再)?(?:停下|停)[，,]?等我(?:说|确认|决定)下一步"#,
            #"(?:我(?:同意|允许)你(?:现在)?(?:看一眼|查看|读取|查询)|你只有(?:读取|查看|查询)权限)(?:[，,]?但(?:不许|不要|不能)(?:改动?|编辑|修改))?"#,
            #"(?:这次|本次)?(?:禁止|不要|别)(?:修改|编辑|改写|改动|删除)(?:记录|条目|数据)"#,
            #"(?:read[- ]only(?:, no \#(mutation))?|leave (?:the |this )?(?:record|entry|item) (?:unchanged|untouched)|you (?:may|can) (?:read|check|look it up)(?: now)?)"#,
            #"(?:please )?(?:do not|don['’]t|never) (?:\#(change)(?: anything)?|make (?:any )?changes)"#,
            #"(?:现在)?可以(?:查看|读取|查阅)|(?:只读|只看|只查)(?:[，,]?(?:别|不要|不能)(?:改|修改|写入))?"#,
            #"(?:请)?(?:不要|别|不许|禁止)(?:修改|编辑|写入|改动|删除)"#,
            #"(?:任何|所有)?(?:编辑|修改|改动|写入|删除)(?:都)?(?:需要|要|必须)(?:先)?(?:征得|得到|获得)?我(?:的)?(?:同意|许可|批准|确认)"#
        ]
        return rules.contains { line.range(of: "\\A(?:\($0))\\z", options: .regularExpression) != nil }
    }

    // Only split off an explicit question about a later step. The prefix
    // must still independently authorize a *single* exact field or existence
    // check. No part of this suffix may supply its source, field or literal.
    private static func beforeFollowUp(_ raw: String) -> String? {
        guard raw.utf8.count <= 768 else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = text.trimmingCharacters(in: CharacterSet(charactersIn:"。.!！？?").union(.whitespacesAndNewlines))
        guard let split = end.lastIndex(where: { ".!?;。！？；\n".contains($0) }) ??
                end.lastIndex(where: { ",，".contains($0) }) else { return nil }
        let suffix = end[end.index(after:split)...].trimmingCharacters(in:.whitespaces).lowercased()
        guard !suffix.isEmpty, suffix == RecallPolicy.direct(suffix), !needsUserInput(suffix) else { return nil }
        let prefix = end[..<split].trimmingCharacters(in:.whitespaces)
        guard !prefix.isEmpty else { return nil }

        // Require an explicit order marker and a subordinate question, in
        // either order. No additional sentence, conditional grant, source,
        // or command is consumed as part of that question.
        let after = #"(?:after(?:wards?| that| (?:you )?(?:have )?(?:the check|check|checked|read|checking|reading|looking (?:this |it )?up)(?: it)?)|once done|(?:and )?then)"#
        let question = #"ask(?: me| us)?(?: (?:if|whether) (?:to (?:continue|proceed)|(?:i|we) (?:want|need) [a-z ]{1,64}|(?:it|the [a-z_]+) (?:looks|makes|is|still) [a-z ]{1,48})| what to do next)?"#
        let completed = #"(?:先)?(?:\#(inspect)|确认)(?:完|到)(?:之|以)?后?"#
        let follow = #"(?:再|然后)?问我(?:还)?(?:(?:是否|要不要|需不需要)[\p{Han}]{1,24}|接下来怎么做)?"#
        func whole(_ pattern: String) -> Bool {
            suffix.range(of:"\\A(?:\(pattern))\\z",options:.regularExpression) != nil
        }
        if whole(#"\#(after),? (?:please )?\#(question)|\#(question) \#(after)"#) {
            guard !suffix.contains(/\b(?:before|unless|until|instead|but|only|except|without|not|never|and|also|another|from|in|using)\b/) else { return nil }
        } else if whole(#"\#(completed)[，,]?\#(follow)"#) {
            guard !suffix.contains(/不要(?:查|读)|之前|才能|别|禁止|只用|改为|清单|项目|账号|工作区|名为|标题/) else { return nil }
        } else { return nil }
        return prefix
    }
}

