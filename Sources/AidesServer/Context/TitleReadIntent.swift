import Foundation

/// A single read plus strictly subordinate clauses. A replacement can discard
/// one old literal. An instruction for a miss cannot introduce another read.
/// No title, table, field or permission is inferred from an example.
struct TitleReadIntent {
    enum Source {
        case collection(String)
        case named([String], kind: String?)
        case localized(String)
        case selected([String])
        case localizedPair(String, String)
    }
    let source: Source
    let title: String
    var presence = false
    // Set by a complete record action, never by a subject or a field
    // extractor. A subsequent scalar or existence request takes precedence.
    var recordAction = false
    var bodyRequested = false
    // A user can explicitly permit a partial answer from selected lists.
    // This never admits an additional source, predicate or output field.
    var allowAuthorizedSubset = false
    var column: String?
    // An area can veto a resolved owner, never break an ownership tie.
    var area: String?
    var choices: Set<String>?
    var excludedName: String?
    // Each named list may have a different permitted output column.
    var projections: [(field: String, kind: String?)] = []

    // A pair of field clauses can use localized names in a different order
    // from the two names in the read command. Bind both sets independently.
    var projectionOwners: [String] = []

    private enum Clause {
        case request(TitleReadIntent)
        case discard(String, owner: String?)
        case column(String)
        case introduction
        case onMiss, missing, notify, content
        case perList
    }

    enum Resolution {
        case notApplicable
        case conflict
        case bound(TitleReadIntent)
    }

    /// Compact selectors still require two independently bound operands.
    /// A bare word in a purpose, condition or filter is not a title.
    static func compact(_ raw: String) -> Self? {
        guard raw.utf8.count <= 512 else { return nil }
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines.union(.init(charactersIn:"。.!！?？")))
        func name(_ token: Substring) -> String? {
            guard let id = literal(token), id != token || id.first?.isUppercase == true else { return nil }
            return id
        }
        if let item = text.wholeMatch(of: /(?:please |could you |can you )?(?:check|search|look in) ([a-z0-9 _-]+?) for (.+)/.ignoresCase()),
           let title = name(item.2) {
            return .init(source:.named([String(item.1)],kind:nil),title:title,recordAction:true)
        }
        if let item = text.wholeMatch(of: /(?:(?:could you |can you )?(?:see|check) (?:if|whether) (.+?) is|is (.+?)) in ([a-z0-9 _-]+)/.ignoresCase()),
           let token = item.1 ?? item.2, let title = name(token) {
            return .init(source:.named([String(item.3)],kind:nil),title:title,presence:true)
        }
        if let item = text.wholeMatch(of: /is there (?:a|an) ([a-z_-]+) (?:called|named|titled) (.+)/.ignoresCase()),
           let title = literal(item.2) {
            return .init(source:.collection(item.1.lowercased()),title:title,presence:true)
        }
        if let item = text.wholeMatch(of: /(?:could you |can you |please )?(?:show|read|pull up|find) (?:me )?the (.+?) ([a-z_-]+)/.ignoresCase()),
           let title = name(item.1) {
            return .init(source:.collection(item.2.lowercased()),title:title,recordAction:true)
        }
        let question = text.replacing(/^(?:请|帮(?:忙|我))?(?:确认(?:一下)?|看看|查一下)\s*/,with:"")
        if let item = question.wholeMatch(of: /(.+?)\s*(?:在(\p{Han}+?)[里中]吗|这[篇条个张](\p{Han}+?)(?:还)?在不在)/),
           let noun = item.2 ?? item.3, let title = name(item.1) {
            return .init(source:.localized(String(noun)),title:title,presence:true)
        }
        if let item = question.wholeMatch(of: /(\p{Han}+?)[里中](?:还)?有\s*(.+?)\s*吗/),
           let title = name(item.2) {
            return .init(source:.localized(String(item.1)),title:title,presence:true)
        }
        return nil
    }

    private static func projectedName(_ token: Substring) -> String? {
        guard let value = literal(token),
              value != token.trimmingCharacters(in: .whitespaces) || value.first?.isUppercase == true
        else { return nil }
        return value
    }
    static func projectedSubject(_ subject: String) -> Self? {
        if let pair = subject.wholeMatch(of: /(.+?) in ([a-z0-9 _-]{1,96})/.ignoresCase()),
           let title = projectedName(pair.1) {
            return .init(source:.named([String(pair.2)],kind:nil),title:title)
        }
        if let pair = subject.wholeMatch(of: /(?:the |my )(.+?) ([a-z_-]+)/.ignoresCase()),
           let title = projectedName(pair.1) {
            return .init(source:.collection(pair.2.lowercased()),title:title)
        }
        if let pair = subject.wholeMatch(of: /(.+?)\s*这[条个篇张](\p{Han}{1,32})/),
           let title = projectedName(pair.1) {
            return .init(source:.localized(String(pair.2)),title:title)
        }
        return nil
    }

    // Bind one output to one record. Never use a requested field to select a
    // table, and never let an unknown remainder fall back to a general read.
    // Only called for explicitly approved cloud storage operations.
    static func projected(_ raw: String) -> Self? {
        guard raw.utf8.count <= 768 else { return nil }
        let parts = raw.split { "，,。.!！？?;；\n".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(parts.count), let first = parts.first, let last = parts.last else { return nil }

        if parts.count == 1 {
            if let item = first.wholeMatch(of: /(?:(?:please )?look up|what(?: is|['’]s)) the ([a-z_]+) of (.+)/.ignoresCase()),
               var row = projectedSubject(String(item.2)) {
                row.column = item.1.lowercased()
                return row
            }
            if let item = first.wholeMatch(of: /(.+?)的(\p{Han}{1,24}?)是什么/),
               var row = projectedSubject(String(item.1)) {
                row.column = String(item.2)
                return row
            }
            if let item = first.wholeMatch(of: /is there (?:a|an) (entry|record|item) (?:titled|named|called) (.+?) in ([a-z0-9 _-]{1,96})/.ignoresCase()),
               let title = literal(item.2) {
                return .init(source:.named([String(item.3)],kind:nil),title:title,presence:true)
            }
            if let item = first.wholeMatch(of: /(?:请)?(?:查一下|确认一下)?(\p{Han}{1,32}?)[里中]有没有(?:一[条篇个张])?(?:叫|名为|标题为)\s*(.+?)\s*的/),
               let title = projectedName(item.2) {
                return .init(source:.localized(String(item.1)),title:title,presence:true)
            }
            return nil
        }

        // A display clause does not provide the operands. Both must come
        // from the preceding action, in either order.
        let field: String?
        if last.wholeMatch(of: /(?:(?:just |only )?(?:tell me|say) (?:if|whether) it exists|is it there)/.ignoresCase()) != nil ||
            last.wholeMatch(of: /(?:只|仅)?(?:告诉我|说)有没有/) != nil {
            field = nil
        } else if let display = last.wholeMatch(of: /(?:what(?: is|['’]s)|(?:only |just )?(?:show|tell me|give me)) its ([a-z_]+)/.ignoresCase()) {
            field = display.1.lowercased()
        } else if let display = last.wholeMatch(of: /(?:只|仅)(?:告诉我|要|显示)(?:它的)?(\p{Han}{1,24})/) {
            field = String(display.1)
        } else { return nil }

        var result: Self?
        if parts.count == 3 {
            if let action = first.wholeMatch(of: /(?:请)?(?:查一下|找找|查看)\s*(.+)/),
               let title = projectedName(action.1),
               let address = parts[1].wholeMatch(of: /在(\p{Han}{1,32}?)[里中]/) {
                result = .init(source:.localized(String(address.1)),title:title)
            }
        } else if case let .request(item) = clause(first) {
            result = item
        } else if let item = compact(first) {
            result = item
        } else if let query = first.wholeMatch(of: /(?:please )?(?:look up|find|check) (.+)/.ignoresCase()) {
            result = projectedSubject(String(query.1))
        } else if let item = first.wholeMatch(of: /(?:请)?在(\p{Han}{1,32}?)[里中]查(?:一下)?\s*(.+)/),
                  let title = projectedName(item.2) {
            result = .init(source:.localized(String(item.1)),title:title)
        }
        guard var row = result, !row.presence, row.column == nil else { return nil }
        if case let .named(labels, _) = row.source, labels.count != 1 { return nil }
        row.presence = field == nil
        row.column = field
        return row
    }

    // A negative output constraint is a consistency check only. It can
    // never supply a source, add a field, or discharge a read prohibition.
    static func excludesOtherOutputs(_ text: String, retaining fields: [String]) -> Bool {
        guard !fields.isEmpty, let request = text.lowercased().wholeMatch(of:
            /(?:do not (?:include|show|return)|no|omit|exclude|leave out) (?:the )?(.+?)(?: please)?/) else { return false }
        let limits = request.1.replacing(" or ",with:" and ").components(separatedBy:" and ")
        guard (1...3).contains(limits.count) else { return false }
        var excluded = Set<String>()
        for term in limits {
            switch term {
            case "other fields", "other columns": continue
            case "ids", "identifiers": excluded.formUnion(["id","version"])
            case "date", "dates": excluded.formUnion(["due","date"])
            case "body", "bodies", "body text": excluded.insert("body")
            case "status", "statuses": excluded.insert("status")
            case "priority", "priorities": excluded.insert("priority")
            default: return false
            }
        }
        // Semantic classes of custom columns cannot be inferred from their names.
        return excluded.isEmpty || (Set(fields).isSubset(of:["status","body","title","due","priority","tags"])
            && excluded.isDisjoint(with:fields))
    }

    // Explicit selectors only. Collect the common title once, then keep
    // each projection tied to the address it modifies. Repetition of the
    // owner is verified by RecordRestriction against the signed operations.
    static func allocatedFields(_ clauses: [String]) -> Resolution? {
        guard let first = clauses.first else { return nil }
        if let task = first.wholeMatch(of:
            /(?:please )?(?:(?:have|ask|let) (?:two|2) assistants (?:to )?)?(?:look up|check|find) the exact title (.+)/.ignoresCase()),
           let name = literal(task.1), clauses.count >= 2,
           let pair = clauses[1].wholeMatch(of: /one in ([a-z0-9_-]+) and one in ([a-z0-9_-]+)/.ignoresCase()) {
            guard (4...5).contains(clauses.count) else { return .conflict }
            var read = Self(source:.named([String(pair.1),String(pair.2)],kind:nil),title:name)
            for field in clauses[2...3] {
                guard let output = field.wholeMatch(of:
                    /for ([a-z0-9_-]+) (?:give me|return|show|report) (?:only )?(?:the )?([a-z_]+)/.ignoresCase())
                else { return .conflict }
                read.projectionOwners.append(String(output.1))
                read.projections.append((output.2.lowercased(),nil))
            }
            if clauses.count == 5, !excludesOtherOutputs(clauses[4],retaining:read.projections.map(\.field)) {
                return .conflict
            }
            return .bound(read)
        }
        guard let selection = first.wholeMatch(of:
            /(?:请)?(?:独自|自己)?(?:核查|核对|查[看询]?)标题\s*([「“『"《‘'].+?[」”』"》’'])(.*)/),
              let title = literal(selection.1) else { return nil }
        var rest = clauses.dropFirst()
        let fields: String
        if selection.2.isEmpty, let next = rest.first,
           let ask = next.wholeMatch(of: /(?:请给我|我要的是|请返回|只给我)(.+)/) {
            fields = String(ask.1)
            rest = rest.dropFirst()
        } else { fields = String(selection.2) }
        guard fields.contains(/[和与及]/) else { return nil }
        guard rest.allSatisfy({ declinesHelpers($0) ||
            $0.wholeMatch(of: /(?:只|仅)(?:给|要|显示)这两(?:个值|项)|不(?:显示|提供|返回)其他(?:字段|列)/) != nil
        }) else { return .conflict }
        let entries = fields.split(omittingEmptySubsequences:false) { "和与及".contains($0) }
        guard entries.count == 2 else { return .conflict }
        var names = [String]()
        var outputs = [(String,String?)]()
        for entry in entries {
            guard let spec = entry.wholeMatch(of: /在?([\p{L}_-]{1,32}?)[里中]?的(.+)/),
                  let key = outputField(spec.2) else { return .conflict }
            names.append(String(spec.1))
            outputs.append((key,nil))
        }
        return .bound(Self(source:.selected(names),title:title,projections:outputs))
    }

    static func parse(_ raw: String) -> Resolution {
        guard raw.utf8.count <= 1024 else {
            // The parser's size limit cannot turn a filter or an existence
            // question into a request for an unfiltered page. Inspect the
            // whole direct instruction, including a selector at the end.
            let direct = RecallPolicy.direct(raw)
            let title = direct.contains(/\b(?:titles?|titled)\b|标题|题为/.ignoresCase())
            let pair = direct.contains(/\b(?:exists?|appears?)\s+in\s+(?:both\s+)?[\p{L}\p{N}_-]{1,48}\s+and\b|在\s*[\p{L}\p{N}_-]{1,48}\s*[和与及、]\s*[\p{L}\p{N}_-]{1,48}\s*(?:是否存在|有没有|是否有)/.ignoresCase())
            return title || pair ? .conflict : .notApplicable
        }
        // Bind a complete request before interpreting conjunctions as
        // list separators. A response on a miss supplies no second target.
        if let query = raw.wholeMatch(of: /\s*(?:please )?(?:check|search|look in) ([\p{L}\p{N}_ -]{1,96}?) for (?:a|an|the) ([a-z_-]+) (?:titled|called|named) ([\p{L}\p{N}_-]{1,120})(?:[,.]\s*|\s+and\s+)(?:tell me|let me know|say so) if (?:there(?:['’]s| is) no match|nothing matches)[.!?]?\s*/.ignoresCase()), raw == RecallPolicy.direct(raw) {
            let address = String(query.1)
            guard !address.contains(/\b(?:or|and|not|except|if|unless|without|instead)\b/.ignoresCase()) else { return .conflict }
            return .bound(Self(source: .named([address], kind: query.2.lowercased()),
                               title: String(query.3), presence: true))
        }
        let parts = raw.split { "，,。.!！？?;；\n".contains($0) }
        // A source restriction, a single shared title and one yes/no
        // question are a complete predicate. Both names still have to bind.
        let labels = parts.map { $0.trimmingCharacters(in: .whitespaces) }
        // The complete per-list construction has explicit address
        // boundaries. Preserve multiword names for exact host binding.
        if labels.count == 2, case .perList = clause(labels[1]),
           let pair = combine([clause(labels[0]), .perList]) {
            return .bound(pair)
        }
        if let request = EnglishPresence.resolve(raw, clauses: labels) { return request }
        if let request = explicitTitleCheck(labels) { return request }
        if let scope = presenceAcrossLists(labels.filter { !declinesHelpers($0) }) { return scope }
        if let first = labels.first, let pair = first.wholeMatch(of:
            /(?:请)?[仅只](?:用|查|使用|查看)(?:已经|已)?(?:选中|选择|勾选)(?:的)?\s*([\p{L}_-]{1,32}?)\s*[和与及、]\s*([\p{L}_-]{1,32})/) {
            guard labels.dropFirst().contains(where: { $0.contains("标题") }) else { return .notApplicable }
            guard labels.count == 3,
                  let read = labels[1].wholeMatch(of:
                    /(?:请|让|请让)?(?:(?:两|二|2)(?:名|位|个)?(?:助手|子任务|子代理))?(?:分别|各自|独立|分头|并行)?(?:查|查找|查询|核对|检查|搜索)(?:一下)?标题(?:为|是|叫)?\s*(.+)/),
                  let title = literal(read.1),
                  labels[2].wholeMatch(of: /(?:请)?(?:分别|逐一|各自)?(?:告诉我|回答|说明|确认|报告|说一下|列出)?(?:有没有|有无|是否存在|是否有)(?:这个标题|该条目|这条记录)?/) != nil
            else { return .conflict }
            return .bound(Self(source: .selected([String(pair.1), String(pair.2)]), title: title, presence: true))
        }
        if let index = labels.firstIndex(where: { $0.lowercased().hasPrefix("for the exact title ") }) {
            // A work-division preamble supplies no authority or operands.
            let prefix = labels.prefix(index).joined(separator: ", ")
            let suffix = labels.dropFirst(index + 2)
            guard (index == 0 || prefix.wholeMatch(of:
                /(?:please )?(?:use|ask) (?:two|2) (?:assistants|subagents|sub-agents)(?:, one per (?:table|list|source))?/.ignoresCase()) != nil),
                labels.indices.contains(index + 1),
                suffix.count <= 1,
                let title = literal(labels[index].dropFirst("for the exact title ".count)),
                let action = labels[index + 1].wholeMatch(of:
                    /(?:give me|show me|return|list|report) (.+?) and (.+)/.ignoresCase()) else { return .conflict }
            var lists = [String]()
            var projections = [(String, String?)]()
            for part in [action.1, action.2] {
                guard let item = part.wholeMatch(of:
                    /(?:(?:its|the) )?([a-z_]+)(?: of the ([a-z_-]+))? in ([a-z0-9 _-]{1,64})/.ignoresCase())
                else { return .conflict }
                lists.append(String(item.3))
                projections.append((item.1.lowercased(), item.2?.lowercased()))
            }
            if let omitted = suffix.first, !excludesOtherOutputs(omitted,retaining:projections.map(\.0)) {
                return .conflict
            }
            return .bound(Self(source: .named(lists, kind: nil), title: title, projections: projections))
        }
        if let pair = fieldQuestions(labels) { return pair }
        let clauses = parts.map { clause($0.trimmingCharacters(in: .whitespaces)) }
        // A recognized action with conflicting or unaccounted operands
        // must not be retried as a generic list request.
        guard clauses.contains(where: { if case .request = $0 { true } else { false } })
        else {
            let direct = RecallPolicy.direct(raw)
            return direct.contains(/\bexact[\s-]+titles?\b|[里中]\s*题为/.ignoresCase()) ? .conflict : .notApplicable
        }
        guard clauses.count <= 4, let read = combine(clauses) else { return .conflict }
        if read.presence {
            let direct = RecallPolicy.direct(raw)
            if direct.contains(/[里中]有(?:名为|标题为|标题叫)/),
               !direct.contains(/(?:吗|[？?])\s*$|^我想确认|^只查/) { return .conflict }
        }
        return .bound(read)
    }

    // A decline of assistance is not a source restriction. Consume it
    // only as a complete clause and keep it effective in the runtime.
    static func declinesHelpers(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.wholeMatch(of:
            /(?:please )?(?:i (?:do not|don['’]t) (?:want|need) (?:you to (?:use|ask) )?|(?:do not|don['’]t|never) (?:use|ask|start|launch|call|involve|spawn|consult) |without (?:using |asking )?|no need (?:for|to use) |no )(?:any |other |any other )?(?:helpers?|assistants?|sub-?agents?|agents?)(?: needed| please| this time| for this)?/) != nil ||
            words.wholeMatch(of:
                /(?:please )?(?:(?:do|handle|check|answer) (?:this|it) (?:yourself|alone|on your own|solo)|work (?:alone|solo|on your own)|(?:do not|don['’]t|never) delegate(?: (?:this|it))?|no delegation|without delegating)/) != nil ||
            text.wholeMatch(of: /(?:这次|本次)?(?:请)?(?:别|不要|不用|无需)(?:分工|委派)/) != nil ||
            text.wholeMatch(of: /也?(?:不要|请勿|别|不用|不需要)(?:启动|使用|开|调用)?(?:子助手|助手|子代理|子任务)/) != nil
    }

    /// Resolve an explicit two-list existence question, irrespective of
    /// whether the user names the lists, the literal or the output first.
    /// Each word is consumed once. Only a quoted operand can contain spaces.
    /// No source discovery, title case folding or implied partial access.
    private struct EnglishPresence {
        var names = [String]()
        var title: String?
        var check = false
        var presence = false

        static func resolve(_ raw: String, clauses: [String]) -> Resolution? {
            guard raw.contains(/\b(?:title|titled|exact-title)\b/.ignoresCase()) else { return nil }
            let direct = RecallPolicy.direct(raw).lowercased()
            guard direct.contains(/\b(?:title|titled|exact-title)\b/),
                  direct.contains(/\b(?:and|then|both|each|per)\b|&/),
                  direct.contains(/\byes(?:\s+or\s+|\s*\/\s*)no\b|\b(?:presence|existence|exists?|appears?|present|match(?:es)?|contains?|which (?:of|lists?|tables?|sources?)|is (?:there |the )?(?:an? |the )?(?:exact )?title)\b/)
            else { return nil }
            // Explicit gap policies are parsed as a unit by the existing
            // restricted subset path. No other "if" can enable a read.
            if direct.contains(/\b(?:unchecked|unverified|unavailable|authorized|approved|selected)\b/),
               direct.contains(/\b(?:unavailable|could not|cannot|couldn['’]t|can['’]t)\b/) { return nil }

            guard clauses.count <= 12 else { return .conflict }
            var intent = Self()
            for clause in clauses where !TitleReadIntent.declinesHelpers(clause) {
                guard intent.consume(clause) else { return .conflict }
            }
            guard intent.check, intent.presence, let value = intent.title, intent.names.count == 2,
                  intent.names[0].caseInsensitiveCompare(intent.names[1]) != .orderedSame else { return .conflict }
            return .bound(TitleReadIntent(source: .selected(intent.names), title: value, presence: true))
        }

        private mutating func consume(_ clause: String) -> Bool {
            // Hold quoted text outside the grammar. A quote can supply one
            // literal but never an operator, answer instruction or table.
            let marker = "\u{fffc}"
            guard !clause.contains(marker) else { return false }
            var text = clause
            var quoted: String?
            if let span = clause.range(of: RecallPolicy.quotePattern, options: .regularExpression) {
                guard let value = TitleReadIntent.literal(clause[span]) else { return false }
                quoted = value
                text.replaceSubrange(span, with: marker)
            }
            var terms = text.split(whereSeparator: \.isWhitespace)[...]
            guard terms.count <= 96 else { return false }
            func take(_ alternatives: String...) -> Bool {
                for phrase in alternatives {
                    let words = phrase.split(separator: " ")
                    if terms.starts(with: words, by: { $0.lowercased() == String($1) }) {
                        terms = terms.dropFirst(words.count)
                        return true
                    }
                }
                return false
            }

            let plain = terms.joined(separator: " ").lowercased()
            if plain.wholeMatch(of:
                /(?:use only|only use) (?:the )?(?:selected|authorized|approved) (?:lists|tables|sources)/) != nil { return true }
            if plain.wholeMatch(of:
                /(?:no|exclude|omit|(?:do not|don['’]t) (?:include|show|return|give me|send)) (?:any )?(?:other |extra |record |row )?(?:fields?|columns?|details?|contents?|metadata|bodies|ids?)/) != nil { return true }

            _ = take("please", "can you", "could you", "would you")
            _ = take("please")
            while !terms.isEmpty {
                if take("and then", "and", "then") {
                    guard !terms.isEmpty else { return false }
                    continue
                }
                if take("only", "just", "separately", "independently", "yourself", "on your own",
                        "for each list", "for each table", "for each source", "for each", "per list", "per table") { continue }
                if take("check", "look up", "look", "search", "verify", "determine", "confirm", "find", "does", "do") {
                    check = true
                    if take("whether", "if") {
                        // Consume only a question about a title, never a
                        // qualifying condition or a deferred approval.
                        guard terms.first?.lowercased() == "the" || terms.first?.lowercased() == "title" ||
                              terms.first?.lowercased() == "exact" else { return false }
                    }
                    continue
                }
                if take("in", "across", "from", "for", "use", "using", "both", "the", "a", "an", "selected", "approved", "authorized") {
                    continue
                }
                if take("exact title match for", "exact-title match for", "exact title", "exact-title", "title is exactly",
                        "title is", "title", "entry titled", "record titled", "item titled", "titled") {
                    guard title == nil, let word = terms.popFirst() else { return false }
                    let value = word == marker ? quoted : TitleReadIntent.literal(word)
                    guard let value, word == marker ||
                          word.wholeMatch(of: /(?:if|and|or|not|in|for|unless|except|without|then|whether|only)/.ignoresCase()) == nil
                    else { return false }
                    title = value
                    continue
                }
                if take("tell me", "show me", "give me", "say", "report", "state", "indicate", "return", "answer", "reply with") {
                    continue
                }
                if take("which", "whether") {
                    _ = take("of", "the", "each")
                    _ = take("lists", "list", "tables", "table", "sources", "source", "it")
                    check = true
                    continue
                }
                if take("is present", "is listed", "is found") {
                    presence = true
                    continue
                }
                if take("is there", "is") {
                    guard title == nil else { return false }
                    check = true
                    presence = true
                    continue
                }
                if take("has", "have", "contains", "contain") {
                    _ = take("it", "a match", "an exact match", "the same title")
                    presence = true
                    continue
                }
                if take("yes or no", "yes/no", "yes / no", "presence", "existence", "match or no match", "found or not found",
                        "exists", "exist", "appears", "appear", "matches", "match") {
                    presence = true
                    continue
                }

                // Consume only an explicit, contiguous pair of single-word
                // names. RecordRestriction must independently bind each
                // against one selected storage operation before any read.
                guard names.isEmpty, let first = terms.popFirst(), take("and then", "and", "&", "then") else { return false }
                _ = take("in")
                guard let second = terms.popFirst(),
                      first.wholeMatch(of: /[\p{L}\p{N}_-]{1,48}/) != nil,
                      second.wholeMatch(of: /[\p{L}\p{N}_-]{1,48}/) != nil else { return false }
                names = [String(first), String(second)]
                _ = take("lists", "tables", "sources")
            }
            return true
        }
    }

    /// Source, selector and visible output are separate. An explicit
    /// missing-list policy can allow an incomplete existence check, never
    /// a substitute list, a wider query or another output column.
    private static func explicitTitleCheck(_ clauses: [String]) -> Resolution? {
        let body = clauses.filter { !declinesHelpers($0) }
        guard let first = body.first else { return nil }
        if let search = first.wholeMatch(of:
            /(?:please )?(?:(?:have|ask|let) (?:separate|two|2) (?:assistants|helpers|sub-?agents) (?:to )?)?(?:look|search|check) for (?:the )?exact title (.+?) in ([a-z0-9_-]{1,48}) and (?:in )?([a-z0-9_-]{1,48})/.ignoresCase()) {
            guard let title = literal(search.1), search.2.lowercased() != search.3.lowercased() else { return .conflict }
            let gap = body.dropFirst().joined(separator: " ").lowercased()
            if gap.wholeMatch(of: /(?:confirm|report|tell me) which (?:list has|lists have) a match/) != nil {
                return .bound(Self(source: .selected([String(search.2), String(search.3)]), title: title, presence: true))
            }
            guard gap.wholeMatch(of:
                /if (?:a|either) (?:list|table) is unavailable (?:leave it marked|mark it) (?:unchecked|unverified)/) != nil
            else { return .conflict }
            return .bound(Self(source: .selected([String(search.2), String(search.3)]), title: title,
                               presence: true, allowAuthorizedSubset: true))
        }
        if let task = first.wholeMatch(of:
            /请?[仅只](?:查[看询]?|读取?)\s*([\p{L}_-]{1,32}?)\s*[里中](?:题为|标题为)\s*(.+?)\s*的(?:记录|条目)的(.+)/) {
            guard let title = literal(task.2), let column = outputField(task.3), body.count <= 2 else { return .conflict }
            var read = Self(source: .selected([String(task.1)]), title: title, column: column)
            if body.count == 2 {
                guard let veto = body[1].wholeMatch(of:
                    /也?(?:不要|请勿|别)(?:查[看询]?|读取?)\s*([\p{L}_-]{1,32})/),
                      veto.1.lowercased() != task.1.lowercased() else { return .conflict }
                read.excludedName = String(veto.1)
            }
            return .bound(read)
        }
        // Do not treat a malformed exact selector as permission to list
        // rows. A separate "For the exact title ..." field query is parsed below.
        if body.contains(where: {
            $0.contains(/\b(?:look|search|check) for (?:the )?exact title\b|[里中]题为/.ignoresCase())
        }) { return .conflict }
        return nil
    }

    /// Independent existence checks are exact-title reads. A compound
    /// instruction can permit checking a strict subset only if it names
    /// the authorization boundary AND asks for the remaining gap.
    private static func presenceAcrossLists(_ clauses: [String]) -> Resolution? {
        guard let first = clauses.first else { return nil }
        let title: String
        let names: [String]
        let suffix = clauses.dropFirst().joined(separator: " ").lowercased()
        if let match = first.wholeMatch(of:
            /(?:please )?(?:(?:have|let|ask) (?:two|2) (?:agents?|assistants?|sub-?agents?) (?:to )?)?(?:(?:independently|separately) )?(?:(?:check|verify|confirm|determine) (?:if|whether)|does) (?:the (?:exact )?title )?(.+?) (?:exists?|appears?) in (?:both )?([\p{L}\p{N}_-]{1,48}) and (?:in )?([\p{L}\p{N}_-]{1,48})/.ignoresCase()) {
            guard let value = literal(match.1) else { return .conflict }
            title = value
            names = [String(match.2), String(match.3)]
            if !suffix.isEmpty && suffix.wholeMatch(of:
                /(?:only use|use only) (?:the )?(?:lists|tables|sources) (?:i (?:have )?(?:authorized|approved|selected)|i['’]ve (?:authorized|approved|selected)) (?:and )?(?:say|report|state|mention|explain|tell me) (?:what|which (?:lists|tables|sources)) you (?:could not|couldn['’]t|cannot|can['’]t) (?:check|verify|access)/) == nil {
                return .conflict
            }
        } else if let match = first.wholeMatch(of:
            /请?(?:(?:让)?(?:两|二|2)(?:位|名|个)(?:助手|子代理|子任务))?(?:分别|分头|各自|独立)?(?:核实|核查|检查|查一下|确认)\s*(?:标题(?:为|是)?)?\s*(.+?)\s*在\s*([\p{L}\p{N}_-]{1,48}?)\s*[和与及、]\s*([\p{L}\p{N}_-]{1,48}?)\s*(?:中|里)?(?:是否存在|有没有|是否有)/) {
            guard let value = literal(match.1) else { return .conflict }
            title = value
            names = [String(match.2), String(match.3)]
            if !suffix.isEmpty && suffix.wholeMatch(of:
                /[仅只](?:使用|查|用)(?:我)?(?:已经|已)(?:授权|批准|选中)的(?:列表|表|来源)\s*(?:并)?(?:指出|说明|告诉我)哪些(?:列表|表|来源)?(?:无法|未能|没有|未)(?:核实|查证|检查|核查|查询)/) == nil {
                return .conflict
            }
        } else {
            // Do not fall through to an unfiltered read for a malformed
            // selector or a table name followed by an extra condition.
            if clauses.contains(where: {
                $0.contains(/\b(?:whether|does|if) .+ (?:exists?|appears?) in (?:both )?[\p{L}\p{N}_-]+ and (?:in )?[\p{L}\p{N}_-]+/.ignoresCase())
            }) {
                return .conflict
            }
            return nil
        }
        guard names[0].caseInsensitiveCompare(names[1]) != .orderedSame else { return .conflict }
        return .bound(Self(source: .selected(names), title: title, presence: true, allowAuthorizedSubset: !suffix.isEmpty))
    }

    /// Two questions about the same literal, or a single title selector
    /// followed by a separately addressed field for each source. Every
    /// clause must be accounted for. A field is an output column only,
    /// never a search predicate or a way to choose between namesakes.
    private static func fieldQuestions(_ parts: [String]) -> Resolution? {
        guard parts.count >= 2 else { return nil }
        let clauses = parts.filter {
            $0.wholeMatch(of: /(?:同名|标题相同)不一定是同一(?:件事|条记录|个项目)|请?(?:把|将)?(?:依据|来源|结果|证据)分开(?:说|列出|说明)?|请?(?:分别|分开)(?:说明|列出|给出)(?:依据|来源|结果|证据)|请?(?:别|不要)把(?:两者|它们|二者)(?:当作|当成|视为)同?一(?:件事|条记录|个项目)/) == nil
        }
        // The shared title is an exact literal. Other instructions, a
        // second selector or an unrecognized field cannot be discarded.
        if let first = clauses.first, let command = first.wholeMatch(of:
            /(?:请|帮我)?(?:分别|各自|逐一|只|仅)?(?:查[看询找]?|读取?|核对)\s*([\p{L}\p{N}_-]{1,32}?)\s*[和与及、]\s*([\p{L}\p{N}_-]{1,32}?)\s*表?[里中]\s*标题(?:为|是|叫)\s*(.+?)\s*的(?:记录|条目)/) {
            guard clauses.count == 3, let value = literal(command.3) else { return .conflict }
            var read = Self(source: .selected([String(command.1), String(command.2)]), title: value)
            for clause in clauses.dropFirst() {
                guard let part = clause.wholeMatch(of:
                    /请?([\p{L}\p{N}_-]{1,32}?)\s*表?[里中]?\s*[只仅]?(?:告诉我|给我|显示|列出|返回|报告|看|需|要|的)(?:它的|其|该条的)?\s*(.+)/),
                    let column = outputField(part.2) else { return .conflict }
                read.projectionOwners.append(String(part.1))
                read.projections.append((column, nil))
            }
            return .bound(read)
        }

        // An unquoted name adjoining a Chinese question needs an
        // unambiguous boundary. Use quotes for compound or Han titles.
        let question = /(?:请问)?([\p{L}\p{N}_-]{1,32}?)\s*(?:表(?:[里中]的?|的)|[里中]的?|的)(?:[那这][条篇项个])?\s*([「“『"《‘'].+?[」”』"》’']|[A-Za-z0-9_-]{1,120})\s*的?\s*(.+)/
        let pairs = clauses.compactMap { $0.wholeMatch(of: question) }
        guard pairs.contains(where: { outputField($0.3) != nil }) else { return nil }
        guard clauses.count == 2, pairs.count == 2,
              let value = literal(pairs[0].2), literal(pairs[1].2) == value,
              let first = outputField(pairs[0].3), let second = outputField(pairs[1].3)
        else { return .conflict }
        return .bound(Self(source: .selected(pairs.map { String($0.1) }), title: value,
                           projections: [(first, nil), (second, nil)]))
    }

    static func outputField(_ phrase: Substring) -> String? {
        if phrase.wholeMatch(of: /(?:当前|完成)?状态(?:是什么|如何)?|(?:已经)?(?:办完|办好|办结|做完|完成|处理完)了?(?:吗|没|没有)|是否(?:已经)?(?:办完|完成|办结)了?/) != nil { return "status" }
        if phrase.wholeMatch(of: /(?:内容|正文)(?:是什么)?|(?:记|写|记录)(?:的是什么|了些?什么)/) != nil { return "body" }
        if phrase.wholeMatch(of: /(?:截止|到期)(?:日|日期|时间)(?:是什么|是哪天)?|(?:哪天|什么时候)(?:截止|到期)/) != nil { return "due" }
        if phrase.wholeMatch(of: /标签(?:是什么|有哪些)?|有哪些标签/) != nil { return "tags" }
        if phrase.wholeMatch(of: /优先级(?:是什么|如何)?/) != nil { return "priority" }
        return nil
    }

    private static func combine(_ parts: [Clause?]) -> Self? {
        var request: Self?
        var rejected: String?
        var oldOwner: String?
        var fallback = false
        var awaitingResponse = false
        var separately = false
        for (index, part) in parts.enumerated() {
            guard let clause = part else { return nil }
            if awaitingResponse {
                guard case .notify = clause else { return nil }
                awaitingResponse = false
                continue
            }
            switch clause {
            case .introduction:
                guard index == 0 else { return nil }
            case .request(let read):
                guard request == nil else { return nil }
                var action = read
                action.recordAction = true
                request = action
            case .discard(let literal, let owner):
                guard rejected == nil, !fallback, request != nil || owner != nil else { return nil }
                rejected = literal
                oldOwner = owner
            case .missing:
                awaitingResponse = true
                fallthrough
            case .onMiss:
                guard request != nil, !fallback, index + (awaitingResponse ? 2 : 1) == parts.count else { return nil }
                fallback = true
            case .notify: return nil
            case .content:
                guard index == parts.count - 1, request != nil, request?.presence == false,
                      request?.column == nil, !fallback else { return nil }
                request?.bodyRequested = true
            case .column(let field):
                guard request != nil, request?.presence == false, request?.column == nil else { return nil }
                request?.column = field
            case .perList:
                guard request != nil, !separately else { return nil }
                separately = true
            }
        }
        guard !awaitingResponse, let request, rejected?.lowercased() != request.title.lowercased() else { return nil }
        if let oldOwner {
            guard case let .localized(current) = request.source, current == oldOwner else { return nil }
        }
        if case let .named(names, _) = request.source, names.count > 1 {
            guard separately, request.presence, rejected == nil else { return nil }
        } else if separately { return nil }
        return request
    }

    // Only a literal value slot may contain paired quotes. Splitting before
    // parsing is safe because all clauses must be consumed and unmatched
    // quotation marks cannot occur in any other slot.
    static func literal(_ raw: Substring) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let quoted = text.range(of: RecallPolicy.quotePattern, options: .regularExpression),
           quoted == text.startIndex..<text.endIndex, let mark = text.first, "「“\"『《‘'".contains(mark) {
            let value = text.dropFirst().dropLast()
            return value.wholeMatch(of: /[\p{L}\p{N}_-][\p{L}\p{N}_ -]{0,119}/) == nil ? nil : String(value)
        }
        return text.wholeMatch(of: /[\p{L}\p{N}_-]{1,120}/) == nil ? nil : text
    }

    private static func clause(_ text: String) -> Clause? {
        if text.wholeMatch(of: /(?:更正一下|我想确认(?:一下)?)/) != nil { return .introduction }
        if let old = text.wholeMatch(of: /(?:之前|先前|刚才)(?:说|提到)的\s*(.+?)\s*(?:不用|不要|别)查了?/),
           let title = literal(old.1) { return .discard(title, owner:nil) }
        if let old = text.wholeMatch(of: /那(?:条|个|篇|张)(?:叫|名为)\s*(.+?)\s*的(\p{Han}{1,32}?)先放一边/),
           let title = literal(old.1) { return .discard(title, owner:String(old.2)) }
        if let old = text.wholeMatch(of: /not (.+)/.ignoresCase()),
           let title = literal(old.1) { return .discard(title, owner:nil) }
        if let display = text.wholeMatch(of: /what(?: is|['’]s) its ([a-z_]+)/.ignoresCase()) {
            return .column(display.1.lowercased())
        }
        if text.wholeMatch(of: /tell me which lists have it/.ignoresCase()) != nil { return .perList }
        if text.wholeMatch(of: /(?:内容|正文)是什么/) != nil { return .content }
        if text.wholeMatch(of: /(?:let me know|tell me|say so|(?:do not|don['’]t) search anywhere else)/.ignoresCase()) != nil {
            return .notify
        }
        if text.wholeMatch(of: /if (?:nothing matches|there(?: is|['’]s) no match|it isn['’]t there)/.ignoresCase()) != nil {
            return .missing
        }
        if text.wholeMatch(of: /(?:如果|若)?(?:没(?:有|搜到|找到|查到))就(?:告诉我|说)(?:没有|没搜到|没找到|没查到)/) != nil {
            return .onMiss
        }
        return english(text) ?? chinese(text)
    }

    private static func english(_ text: String) -> Clause? {
        if let search = text.wholeMatch(of: /(?:please )?(?:look in|check|search) ([a-z0-9 _-]{1,96}?) for (?:the )?exact title (.+)/.ignoresCase()),
           let title = literal(search.2) {
            return .request(Self(source:.named([String(search.1)],kind:nil),title:title))
        }
        if let search = text.wholeMatch(of: /(?:please )?(?:look in|check|search) ([a-z0-9 _-]{1,96}?) for (?:a|an|the) ([a-z_-]+) (?:titled|called|named) (.+)/.ignoresCase()),
           let title = literal(search.3) {
            let kind = search.2.lowercased()
            if let pair = search.1.wholeMatch(of: /(.+?) and (.+?) separately/.ignoresCase()),
               ["entry","record","item"].contains(kind) {
                return .request(Self(source:.named([String(pair.1),String(pair.2)],kind:nil),title:title,presence:true))
            }
            return .request(Self(source:.named([String(search.1)],kind:kind),title:title))
        }
        guard let action = text.wholeMatch(of: /(?:please )?(?:(?:get|show|check) the ([a-z_]+) of|check(?: (whether) there(?: is|['’]s))?) (?:a|an|the) ([a-z_-]+) (?:titled|named|called) (.+?) in ([a-z0-9 _-]{1,96})/.ignoresCase()),
              let title = literal(action.4) else { return nil }
        return .request(Self(source:.named([String(action.5)],kind:action.3.lowercased()),
                             title:title,presence:action.2 != nil,column:action.1?.lowercased()))
    }

    private static func chinese(_ text: String) -> Clause? {
        if let read = text.wholeMatch(of: /(?:我要|请)?查的是(\p{Han}{1,32}?)\s*([「“『"].+)/),
           let title = literal(read.2) {
            return .request(Self(source:.localized(String(read.1)),title:title))
        }
        if let read = text.wholeMatch(of: /(?:请|帮我)?(?:看一下|找下|查找|查一下)标题(?:为|叫|是)\s*(.+?)\s*的(\p{Han}{1,32}?)(写了什么)?/),
           let title = literal(read.1) {
            return .request(Self(source:.localized(String(read.2)),title:title,bodyRequested:read.3 != nil))
        }
        guard let search = text.wholeMatch(of: /(?:请)?(?:只查|在)?(\p{Han}{1,32}?)表?[里中](有(?:没有)?|[只仅]?(?:查|搜)(?:索)?)(?:标题为|名为|标题叫)\s*(.+?)\s*的(\p{Han}{1,32}?)吗?/),
              let title = literal(search.3) else { return nil }
        let noun = String(search.1)
        guard String(search.4) == noun || ["条目","记录"].contains(String(search.4)) else { return nil }
        return .request(Self(source:.localized(noun),title:title,presence:search.2.hasPrefix("有")))
    }
}
