import Foundation

// A question about one existing record has independent operands. A table
// named twice has to agree. The field cannot break a tie between owners.
// Do not interpret a question about past events as current-list evidence.
extension TitleReadIntent {
    static func scalar(_ raw: String, lists: [ComponentContextRead]) -> Resolution? {
        guard raw.utf8.count <= 768 else { return nil }
        let outer = RecallPolicy.direct(raw)
        // A named item in a hypothetical or a question about an earlier
        // action is not a request to inspect the current row. Do not let the
        // less specific title scanner discard that distinction.
        if outer.contains(/\b(?:named|called|titled)\b/.ignoresCase()),
           outer.contains(/^\s*(?:did|had|was|were|if|unless|suppose|assuming|imagine)\b/.ignoresCase()) {
            return .conflict
        }
        var parts = raw.split { "，,。.!！？?;；\n".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
        // In an indirect question about a displayed value, the noun before
        // the passive verb is the field. The last word before "on" is not
        // a schema key. Bind the subject with the usual exact collection rule.
        if let body = parts.last, let passive = body.wholeMatch(of:
            /(?:(?:could|can|would) you |please )?(?:check|verify|confirm) how (?:the )?([a-z_]+) is (?:[a-z]+ed|shown|written) on (.+)/.ignoresCase()) {
            guard raw == outer, parts.count <= 2,
                  case .bound(var read) = subject(String(passive.2), address:nil, choices:nil),
                  case .collection = read.source else { return .conflict }
            if parts.count == 2 {
                guard let area = parts[0].wholeMatch(of:
                    /(?:for|in) (?:the )?([\p{L}\p{N}_ -]{1,96}?) index/.ignoresCase()) else { return .conflict }
                read.area = String(area.1)
            }
            read.presence = false
            read.column = passive.1.lowercased()
            return .bound(read)
        }
        if let linked = linkedField(parts, interrogative: raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .last.map({ "?？".contains($0) }) == true) { return .bound(linked) }
        if let field = addressedProjection(parts, lists:lists) { return field }
        if let field = separateRead(parts, lists:lists) { return field }
        if let query = singleField(parts, lists:lists) { return query }
        if let query = presenceByOwner(parts) { return query }
        if let allocation = allocatedFields(parts) { return allocation }
        if let comparison = comparePresence(parts) { return comparison }
        guard (1...4).contains(parts.count) else { return nil }
        if parts.count > 1, parts.last?.lowercased() == "please" { parts.removeLast() }
        // A repeated output restriction must agree with the requested column.
        if parts.count == 2,
           let display = parts[1].wholeMatch(of: /(?:just|only) (?:the )?([a-z_]+)/.ignoresCase()),
           let base = projected(parts[0]) {
            return base.column == display.1.lowercased() ? .bound(base) : .conflict
        }
        if parts.count == 2,
           parts[1].wholeMatch(of: /(?:just |only )?(?:tell me|say) (?:if|whether) it exists/.ignoresCase()) != nil,
           let find = parts[0].wholeMatch(of: /(?:(?:could|can|would) you |please )?(?:find|look for|check) (.+)/.ignoresCase()) {
            return subject(String(find.1), address: nil, choices: nil)
        }
        if parts.count == 2, parts[1].wholeMatch(of: /that(?: is|['’]s) all(?: I need)?/.ignoresCase()) != nil {
            parts.removeLast()
        }
        // A standalone "field of subject" already has an address-aware
        // path. A collection noun alone may verify a column there, but
        // cannot certify that the complete command has been discharged.
        let standaloneField = parts.count == 1 &&
            parts[0].contains(/^what(?: is|['’]s) the [a-z_]+ of\x20/.ignoresCase())
        if !standaloneField, let question = focusedField(parts, lists:lists) { return question }
        if let result = addressedQuestion(parts, lists: lists) { return result }
        if parts.count == 1, let read = englishScalar(parts[0]) { return read }
        return localizedScalar(parts, lists: lists)
    }

    /// A read can be a separate imperative before or after a scalar
    /// question. Account for both clauses in full. The imperative must
    /// carry no operand or precondition. Never trim a suffix and send
    /// the remaining fragment through the general list fallback.
    private static func separateRead(_ clauses: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard clauses.count == 2 else { return nil }
        func action(_ clause: String) -> Bool {
            clause.wholeMatch(of:
                /(?:请|麻烦|帮我)?(?:你)?(?:现在)?(?:核对|查(?:看|询)?|看|读取)(?:一下|下)?|(?:please )?(?:check|verify|look it up|read it)(?: now)?/.ignoresCase()) != nil
        }
        let first = action(clauses[0])
        guard first != action(clauses[1]) else { return nil }
        let phrase = clauses[first ? 1 : 0]
        if let item = attribute(phrase, address:nil, localized:false, lists:lists), item.column != nil {
            return .bound(item)
        }
        // A bare title needs a word boundary. Quoted titles use the
        // same whole literal check as other explicit list requests.
        guard let field = phrase.wholeMatch(of:
            /(?:我(?:想|要|需要)知道)?(\p{Han}{1,32}?)(\s+[a-zA-Z0-9_-]+|\s*[「“『"《‘'].+?[」”』"》’'])\s*的(\p{Han}+)/),
              let name = literal(field.2), let key = outputField(field.3) else { return nil }
        return .bound(Self(source:.localized(String(field.1)),title:name,column:key))
    }

    /// Reduce only a complete single-record question. A contrast must carry
    /// its own address, and a prior observation cannot turn into a second
    /// read. The existing row resolver still checks uniqueness, schema and
    /// the actual proposed selector against the frozen operation.
    private static func focusedField(_ clauses: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard (1...4).contains(clauses.count) else { return nil }
        var parts = clauses[...]
        var selected: String?
        var excluded: String?
        var mentionedTitle: String?
        var ownerIsLocal = false
        if parts.count > 1, let first = parts.first {
            if let mention = first.wholeMatch(of: /(.+?) is also in ([a-z0-9_-]+)/.ignoresCase()),
               let value = literal(mention.1) {
                mentionedTitle = value
                excluded = String(mention.2)
                parts = parts.dropFirst()
            } else if let mention = first.wholeMatch(of: /(\p{Han}{1,32})也有同名的/) {
                excluded = String(mention.1)
                parts = parts.dropFirst()
            } else if parts.count >= 3, let address = first.wholeMatch(of:
                /(?:check|look in|search) ([a-z0-9_-]+)|(?:我查的是|[仅只](?:查|看))(\p{Han}{1,32})/.ignoresCase()),
                      let exception = parts.dropFirst().first?.wholeMatch(of:
                /not ([a-z0-9_-]+)|(?:不是|(?:不用|不要|别)(?:看|查))(\p{Han}{1,32})/.ignoresCase()) {
                selected = (address.1 ?? address.2).map(String.init)
                excluded = (exception.1 ?? exception.2).map(String.init)
                ownerIsLocal = address.2 != nil
                parts = parts.dropFirst(2)
            }
        }
        guard let predicate = parts.first,
              var item = attribute(predicate, address:selected, localized:ownerIsLocal, lists:lists),
              let column = item.column else { return nil }
        if let mentionedTitle, !mentionedTitle.utf8.elementsEqual(item.title.utf8) { return .conflict }
        if let excluded { item.excludedName = excluded }
        for clause in parts.dropFirst() {
            if clause.lowercased() == "please" || excludesOtherOutputs(clause,retaining:[column]) { continue }
            if let omit = clause.wholeMatch(of: /(?:不用|无需|不要)(?:告诉我|显示|返回)(\p{Han}+)|(\p{Han}+)(?:不用|不需要)/),
               let field = omit.1 ?? omit.2, let ignored = outputField(field) ?? (field == "日期" ? "due" : nil),
               ["body","status","priority","due","tags"].contains(column), ignored != column { continue }
            if let echo = clause.wholeMatch(of: /(?:说|显示|给)(\p{Han}+)(?:即可|就好)/),
               outputField(echo.1) == column { continue }
            return .conflict
        }
        return .bound(item)
    }

    // An explicit list, the record's noun and the requested projection
    // occupy separate slots. Never feed the tail of a noun phrase to the
    // generic title parser. The noun can veto but cannot choose a binding.
    private static func addressedProjection(_ parts: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard parts.count == 1, let clause = parts.first,
              RecallPolicy.direct(clause).contains(/查|读取|确认|核对|找出|有没有|有无/) else { return nil }
        let command = clause.replacing(/^(?:请|帮我|只需)?(?:确认|核对)?/,with:"")
        guard let phrase = command.wholeMatch(of:
            /(?:从|在)?\s*([a-zA-Z][a-zA-Z0-9_-]*)\s*[里中]?\s*(?:查(?:一下|清|看)?|读取|找出|确认)?\s*(.+)/) else { return nil }
        let table = String(phrase.1)
        let predicate = phrase.2
        let names = lists.filter { $0.hasListName(table) }
        let label = predicate.replacing(/^(?:是否存在|有无|有没有)/,with:"")
        if let named = label.wholeMatch(of: /(?:标题(?:为|是)|名为|叫)\s*(.+?)\s*的(\p{Han}+)/) {
            guard let title = literal(named.1), named.1.first?.isUppercase == true || title != named.1,
                  names.count == 1, let noun = names.first?.localListNoun,
                  !noun.isEmpty, named.2.hasPrefix(noun) else { return .conflict }
            let requested = named.2.dropFirst(noun.count)
            let owner = Source.named([table],kind:nil)
            if requested.isEmpty, label != predicate {
                return .bound(Self(source:owner,title:title,presence:true))
            }
            guard label == predicate, let field = outputField(requested) else { return .conflict }
            return .bound(Self(source:owner,title:title,column:field))
        }
        guard clause.contains(/从|在|[里中]/), let field = predicate.wholeMatch(of: /(.+?)\s*(?:现在|当前)?的(\p{Han}+)/),
              let title = literal(field.1), field.1.first?.isUppercase == true || title != field.1,
              let key = outputField(field.2) else { return nil }
        return .bound(Self(source:.named([table],kind:nil),title:title,column:key))
    }

    // One affirmative question may distribute its operands over two
    // clauses. Keep the declaration and the projection separate. A field
    // cannot select the collection, or disambiguate a missing record.
    private static func singleField(_ clauses: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard (1...2).contains(clauses.count), let first = clauses.first,
              let last = clauses.last else { return nil }
        func proper(_ token: Substring) -> String? {
            guard let name = literal(token), name != token || name.first?.isUppercase == true else { return nil }
            return name
        }
        func requested(_ raw: Substring) -> String? {
            let field = raw.trimmingCharacters(in: .whitespaces)
                .replacing(/^(?:(?:现在|目前|当前)(?:是|的)?)?(?:是什么|什么|啥|的)?/, with:"")
                .replacing(/(?:给我(?:看看|看)?|是多少|设(?:的|成)是?(?:啥|什么)了?|写(?:的|了)(?:啥|什么)|了)?[吗呢吧呀]?$/, with:"")
            return outputField(field[...])
        }
        if clauses.count == 2, let q = first.wholeMatch(of: /(?:请|麻烦|帮忙|帮我)?(?:翻|看|查|读)(?:一下|一眼|下|看)?\s*(.+?)\s*[这那][个条篇项张](\p{Han}+)/),
           let name = proper(q.1), let field = requested(last[...]) {
            return .bound(Self(source:.localized(String(q.2)),title:name,column:field))
        }
        if clauses.count == 2 {
            if let declaration = first.wholeMatch(of:
                /(?:the|my) ([a-z_-]+)(?: (?:name|title) is| is (?:called|named|titled)) (.+)/.ignoresCase()),
               let name = proper(declaration.2) {
                let source = Source.collection(declaration.1.lowercased())
                if last.wholeMatch(of: /is it (?:in|on) (?:the|my) list/.ignoresCase()) != nil {
                    return .bound(Self(source: source, title: name, presence: true))
                }
                guard let field = last.wholeMatch(of:
                    /(?:what is|all i need is|i (?:only )?need|(?:please )?(?:give|tell|show)(?: me)?) its (?:current )?([a-z_]+)/.ignoresCase()) else { return .conflict }
                return .bound(Self(source: source, title: name, column:field.1.lowercased()))
            }
            if let item = first.wholeMatch(of: /(?:我问的是|我说的是)(\p{Han}{1,16}?)\s*(\p{Lu}[a-zA-Z0-9_-]*|[「“『"].+?[」”』"])/),
               let name = proper(item.2) {
                guard let field = last.wholeMatch(of: /(?:只要|只需)?(\p{Han}+?)(?:给我|告诉我)(?:就好|就行|即可)?/),
                      let key = requested(field.1) else { return .conflict }
                return .bound(Self(source:.localized(String(item.1)),title:name,column:key))
            }
            if let declaration = first.wholeMatch(of:
                /(?:有一[项个条篇]|这[项个条篇])?(\p{Han}{1,12}?)(?:的标题是|名是|名为|名叫|叫)\s*(.+)/),
               let name = proper(declaration.2) {
                let source = Source.localized(String(declaration.1))
                if last.wholeMatch(of: /它在(?:我的)?(?:清单|列表)里吗|(?:清单|列表)里有它吗/) != nil {
                    return .bound(Self(source:source,title:name,presence:true))
                }
                guard let output = last.wholeMatch(of:
                    /(?:我只?需[要]?|我想知道|请(?:把|告诉我)|给我|调出)(?:它的?)?(.+?)(?:给我|就行|就好)?/),
                      let key = requested(output.1) else { return .conflict }
                return .bound(Self(source:source,title:name,column:key))
            }
            // Purpose statements carry no title, table, filter or veto.
            // Anything beyond a first-person activity stays unconsumed.
            guard first.wholeMatch(of:
                /(?:i(?: am|['’]m) (?:planning|organizing|reviewing) my [a-z-]+|for my (?:check-in|meeting|review|report)|i want to avoid a duplicate)/.ignoresCase()) != nil ||
                first.wholeMatch(of: /(?:请|帮我|帮忙|麻烦)?(?:看|查|确认|翻|瞅)(?:一下|下|看|瞅)?|劳驾|我在(?:排|整理|准备)(?:今天的)?(?:工作|资料|计划)|(?:我)?要给同事回话|我怕重复记/) != nil else { return nil }
        }
        let command = last.replacing(/^(?:(?:can|could|would) you |please )/.ignoresCase(), with:"")
        if let q = command.wholeMatch(of: /look in ([a-z0-9_-]+) for the (?:current )?([a-z_]+) of (.+)/.ignoresCase()),
           let name = proper(q.3) {
            return .bound(Self(source:.named([String(q.1)],kind:nil),title:name,column:q.2.lowercased()))
        }
        if let q = command.wholeMatch(of: /(?:just )?(?:check|see) (?:if|whether) ([a-z0-9_-]+) has (.+)/.ignoresCase()) {
            return subject(String(q.2),address:String(q.1),choices:nil)
        }
        if let q = command.wholeMatch(of: /(?:check what ([a-z_]+) (.+) is in|mind checking (?:the )?([a-z_]+) on (.+)|what does the ([a-z_]+) of (.+) say)/.ignoresCase()),
           let field = q.1 ?? q.3 ?? q.5, let phrase = q.2 ?? q.4 ?? q.6,
           let item = projectedSubject(String(phrase)) {
            return .bound(Self(source:item.source,title:item.title,column:field.lowercased()))
        }
        if let q = command.wholeMatch(of: /(?:look up|read|get|pull up|find|check|tell me|show me) the (?:current )?([a-z_]+) of (.+) (?:from|in) ([a-z_-]+)/.ignoresCase()),
           let name = proper(q.2) {
            return .bound(Self(source:.named([String(q.3)],kind:nil),title:name,column:q.1.lowercased()))
        }
        if let q = command.wholeMatch(of: /(?:do (?:i|we) (?:already )?have|is there|(?:check|see) (?:if|whether) (?:i|we) have) (.+)/.ignoresCase()) {
            return subject(String(q.1),address:nil,choices:nil)
        }
        if let q = command.wholeMatch(of: /(?:check|see|confirm) whether (.+) is (?:on|in) (?:my|the) ([a-z_-]+) list/.ignoresCase()),
           let name = proper(q.1) {
            return .bound(Self(source:.collection(q.2.lowercased()),title:name,presence:true))
        }
        if let q = command.wholeMatch(of: /(?:check|see|confirm) whether ([a-z_-]+) has (.+)/.ignoresCase()) {
            return subject(String(q.2),address:String(q.1),choices:nil)
        }
        if clauses.count == 2, let item = attribute(last,address:nil,localized:false,lists:lists) {
            return .bound(item)
        }
        let body = last.replacing(/^(?:能)?(?:请|麻烦|帮我|帮忙)?(?:查|看|翻|瞄|瞅|瞧|找出|确认|核实|调出)(?:一下|一眼|下|看|查|瞅|瞧)?\s*/,with:"")
        if let q = body.wholeMatch(of: /(.+?)\s*在(?:我的)?(\p{Han}+?)[里中]吗/),
           let name = proper(q.1) { return .bound(Self(source:.localized(String(q.2)),title:name,presence:true)) }
        if let q = body.wholeMatch(of: /([a-zA-Z_-]+)\s*[里中](?:有无|有没有)名为\s*(.+?)\s*的(\p{Han}+)/),
           let name = proper(q.2) {
            let eligible = lists.filter { $0.hasListName(String(q.1)) }
            guard eligible.count == 1, eligible.first?.localListNoun == String(q.3) else { return .conflict }
            return .bound(Self(source:.named([String(q.1)],kind:nil),title:name,presence:true))
        }
        if let q = last.wholeMatch(of: /(?:请|帮我)?从\s*([a-zA-Z_-]+)\s*[里中]?查(?:一下|下)?\s*(.+?)\s*的(\p{Han}+)/),
           let name = proper(q.2), let field = requested(q.3) {
            return .bound(Self(source:.named([String(q.1)],kind:nil),title:name,column:field))
        }
        if let q = body.wholeMatch(of: /(\p{Han}{1,16})[里中](?:有没有|有无)(?:标题为|名为|叫)\s*(.+?)\s*的[那这]一?[条项篇]吗?/),
           let name = proper(q.2) {
            return .bound(Self(source:.localized(String(q.1)),title:name,presence:true))
        }
        if let q = body.wholeMatch(of: /(?:有无|有没有)(?:一[项条个篇])?(\p{Han}{1,16}?)(?:标题为|名为|叫)\s*(.+?)吗?/),
           let name = proper(q.2) {
            return .bound(Self(source:.localized(String(q.1)),title:name,presence:true))
        }
        if let q = body.wholeMatch(of: /(?:有没有|有)一?[条项篇]?(?:标题为|名为|叫)\s*(.+?)\s*的(\p{Han}+?)吗?/),
           let name = proper(q.1), body.hasPrefix("有没有") || body.hasSuffix("吗") {
            return .bound(Self(source:.localized(String(q.2)),title:name,presence:true))
        }
        if let q = body.wholeMatch(of: /名为\s*(.+?)\s*的(\p{Han}+)/) ??
                body.wholeMatch(of: /(.+?)\s*这[个条篇项张](\p{Han}+)/), let name = proper(q.1) {
            guard !body.hasPrefix("名为") || last != body else { return nil }
            let owners = Set(lists.compactMap(\.localListNoun)).filter { !$0.isEmpty && q.2.hasPrefix($0) }
            guard owners.count == 1, let owner = owners.first, let key = requested(q.2.dropFirst(owner.count)) else { return nil }
            return .bound(Self(source:.localized(owner),title:name,column:key))
        }
        if let q = body.wholeMatch(of: /(\p{Han}{1,16}?)\s*(\p{Lu}[a-zA-Z0-9_-]*|[「“『"].+?[」”』"])\s*(?:现在|目前|的)(.+?)(?:给我)?/),
           let name = proper(q.2), let key = requested(q.3), lists.contains(where: { $0.localListNoun == String(q.1) }) {
            return .bound(Self(source:.localized(String(q.1)), title:name, column:key))
        }
        return nil
    }

    private static func attribute(_ text: String, address: String?, localized: Bool, lists: [ComponentContextRead]) -> Self? {
        func named(_ subjectText: Substring, _ field: String) -> Self? {
            if let address {
                guard let name = standalone(subjectText) else { return nil }
                return Self(source:localized ? .localized(address) : .named([address],kind:nil), title:name,column:field)
            }
            if case var .bound(item)? = subject(String(subjectText), address:nil, choices:nil) {
                item.presence = false
                item.column = field
                return item
            }
            // The projected form already understands "title in table" and
            // "the title noun". Only reuse its address and literal grammar.
            guard let pair = projectedSubject(String(subjectText)) else { return nil }
            return Self(source:pair.source,title:pair.title,column:field)
        }
        func standalone(_ token: Substring) -> String? {
            guard let name = literal(token),
                  name != token.trimmingCharacters(in:.whitespaces) || name.first?.isUppercase == true else { return nil }
            return name
        }
        // The field and the addressed subject are independent operands.
        // An explicit collection noun must agree with an explicit list.
        let command = text.replacing(/^(?:(?:can|could|would) you |please )/.ignoresCase(), with:"")
        if let query = command.wholeMatch(of: /(?:look up|read|check|find|get|pull up|confirm|tell|show)(?: me)? the (?:current )?([a-z_]+) (?:of|for|on) (.+)/.ignoresCase()) {
            return named(query.2,query.1.lowercased())
        }
        if let query = text.wholeMatch(of: /what is the body text of (.+)/.ignoresCase()) {
            return named(query.1,"body")
        }
        if let query = text.wholeMatch(of: /what ([a-z_]+) does (.+) have/.ignoresCase()) {
            return named(query.2,query.1.lowercased())
        }
        if let query = text.wholeMatch(of: /what does (.+) say|what (?:is|['’]s) written in (.+)/.ignoresCase()),
           let phrase = query.1 ?? query.2 { return named(phrase,"body") }
        if let query = text.wholeMatch(of: /(?:what is|just|only|i (?:only |just )?need) (?:the )?([a-z_]+) (?:of|for|on) (.+)/.ignoresCase()) {
            return named(query.2,query.1.lowercased())
        }
        let question = text.replacing(/^(?:请|麻烦|帮我|我)?(?:现在)?(?:告诉我|确认|核对|查|核|读|看|只想看|要的是)(?:一下|下|看)?\s*/, with:"")
        if address != nil, localized, let query = question.wholeMatch(of: /(.+?)\s*的?(\p{Han}+?)(?:是多少|是什么)?/),
           let key = outputField(query.2) { return named(query.1,key) }
        if address == nil, let query = question.wholeMatch(of:
            /(\p{Han}{1,32}?)\s*([「“『"《‘'].+?[」”』"》’'])的(\p{Han}+)/),
           let name = literal(query.2), let key = outputField(query.3) {
            return Self(source:.localized(String(query.1)),title:name,column:key)
        }
        if address == nil, let query = question.wholeMatch(of:
            /(.+?)\s*这[个条篇项张](\p{Han}{2,64})/), let name = standalone(query.1) {
            // Component nouns may end in a verb character. Locate the
            // noun before interpreting the complete field question.
            let candidates = lists.compactMap { op -> Self? in
                guard let noun = op.localListNoun, !noun.isEmpty, query.2.hasPrefix(noun) else { return nil }
                let tail = query.2.dropFirst(noun.count)
                guard let phrase = tail.wholeMatch(of: /(?:现在|目前)?(?:是什么|的)?(.+)/),
                      let key = outputField(phrase.1) else { return nil }
                return Self(source:.localized(noun),title:name,column:key)
            }
            return candidates.count == 1 ? candidates[0] : nil
        }
        return nil
    }

    // A table may be introduced before the existence question. Reuse the
    // selector, never a previous answer, when the next clause asks exactly
    // the same question of a second table. A qualified noun must still
    // agree with every address. Negative clauses can only veto an address.
    private static func presenceByOwner(_ clauses: [String]) -> Resolution? {
        guard (1...6).contains(clauses.count), let first = clauses.first else { return nil }
        var rest = clauses.dropFirst()
        if let address = first.wholeMatch(of: /in ([a-z0-9_-]{1,48})/.ignoresCase()),
           let question = rest.first?.wholeMatch(of: /does (.+) exist/.ignoresCase()) {
            guard case let .bound(item)? = subject(String(question.1), address:String(address.1), choices:nil),
                  case let .named(names, kind) = item.source else { return .conflict }
            rest = rest.dropFirst()
            if rest.isEmpty { return .bound(item) }
            guard let repeatIn = rest.first?.wholeMatch(of:
                /(?:and )?(?:(?:can|could|would) you |please )?(?:check|verify|confirm) (?:the same|that same title) in ([a-z0-9_-]{1,48})/.ignoresCase()),
                  kind == nil, repeatIn.1.lowercased() != address.1.lowercased()
            else { return .conflict }
            var approved = false
            var missing = false
            for clause in rest.dropFirst() {
                if !approved, clause.wholeMatch(of:
                    /(?:use only (?:the )?(?:approved|selected|authorized) (?:lists|sources|tables)|use (?:the )?(?:approved|selected|authorized) (?:lists|sources|tables) only)/.ignoresCase()) != nil {
                    approved = true
                } else if !missing, clause.wholeMatch(of:
                    /mark (?:anything|any (?:list|source|table)) you (?:cannot|could not|can['’]t) (?:check|verify) (?:as )?(?:unchecked|unverified)/.ignoresCase()) != nil {
                    missing = true
                } else { return .conflict }
            }
            return .bound(Self(source:.selected(names + [String(repeatIn.1)]), title:item.title,
                               presence:true, allowAuthorizedSubset:approved && missing))
        }
        guard let prefix = first.wholeMatch(of:
            /(?:请)?[只仅](?:查[询看]?|看|核对)(\p{Han}{1,32}?)(?:标题(?:有没有|是否有)\s*(.+))?/) else { return nil }
        let address = String(prefix.1)
        let value: String
        if let literalText = prefix.2 {
            guard let name = literal(literalText) else { return .conflict }
            value = name
        } else {
            guard let subject = rest.first?.wholeMatch(of:
                /(?:题为|标题[为是])\s*(.+?)\s*的(\p{Han}{1,32}?)(?:存在吗|是否存在|有吗)/) else { return nil }
            guard subject.2 == address, let name = literal(subject.1) else { return .conflict }
            value = name
            rest = rest.dropFirst()
        }
        var item = Self(source:.localized(address),title:value,presence:true)
        for clause in rest where !declinesHelpers(clause) {
            if clause.wholeMatch(of: /[只仅](?:告诉我|报告|回答)(?:有无|有没有|是否存在)/) != nil { continue }
            guard item.excludedName == nil,
                  let exclusion = clause.wholeMatch(of:
                    /(?:不要|别)把(?:同名)?(\p{Han}{1,32}?)(?:计入|算进去|算进来)|(\p{Han}{1,32}?)先?(?:不用管|不用看|不要看)/),
                  let name = exclusion.1 ?? exclusion.2, name != address else { return .conflict }
            item.excludedName = String(name)
        }
        return .bound(item)
    }

    // Resolve the two list names separately against approved schema labels.
    // An excluded title is a consistency check, never a second search.
    private static func comparePresence(_ parts: [String]) -> Resolution? {
        guard (3...5).contains(parts.count),
              let owners = parts[0].wholeMatch(of: /(?:请)?(?:查|查询|查看|核对)(\p{Han}{1,32}?)[和与、](\p{Han}{1,32}?)(?:两[个张份])?(?:清单|列表|表)/)
        else { return nil }
        var clauses = parts.dropFirst()
        if clauses.last?.wholeMatch(of: /(?:不用|无需|不要)(?:告诉我|给出|展示|列出)(?:具体)?(?:内容|正文|详情)/) != nil {
            clauses = clauses.dropLast()
        }
        guard owners.1 != owners.2,
              clauses.last?.wholeMatch(of: /分别(?:说|确认|告诉我|说明)(?:有没有|是否存在)/) != nil
        else { return .conflict }
        var title: String?
        var excluded: String?
        for part in clauses.dropLast() {
            if let positive = part.wholeMatch(of: /(?:(?:想|要)?查的(?:标题)?|标题)[是为]\s*(.+)/),
               let value = literal(positive.1), title == nil {
                title = value
            } else if let negative = part.wholeMatch(of: /不是\s*(.+)/),
                      let value = literal(negative.1), excluded == nil {
                excluded = value
            } else { return .conflict }
        }
        guard let title, title != excluded else { return .conflict }
        return .bound(Self(source:.localizedPair(String(owners.1), String(owners.2)), title:title, presence:true))
    }

    // Treat the collection, the literal and the question as independent
    // operands. A leading address and a trailing address cannot override
    // each other. Reuse subject() for agreement with the declared kind.
    private static func addressedQuestion(_ parts: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard (1...2).contains(parts.count), let first = parts.first, let last = parts.last else { return nil }
        var address: String?
        if parts.count == 2, let scope = first.wholeMatch(of: /in ([a-z0-9 _-]{1,96})/.ignoresCase()) {
            address = String(scope.1)
        }
        if parts.count == 1 || address != nil {
            if let field = last.wholeMatch(of: /what(?: is|['’]s) the ([a-z_]+) of (.+)/.ignoresCase()),
               let result = subject(String(field.2), address:address, choices:nil) {
                guard case .bound(var item) = result else { return .conflict }
                guard case .named = item.source else { return nil }
                item.column = field.1.lowercased()
                item.presence = false
                return .bound(item)
            }
            // A present-state predicate can project only a declared enum
            // value. Resolve the table independently in RecordRestriction.
            // This supplies the current state, never evidence of past changes.
            if let address, let state = last.wholeMatch(of:
                /[Ii]s (\p{Lu}[\p{L}\p{N}_-]{0,119}|[“"‘'].+?[”"’']) still ([a-z_-]+)/),
               let title = literal(state.1),
               !["it","that","this","there"].contains(title.lowercased()) {
                return .bound(Self(source:.named([address],kind:nil), title:title, choices:[String(state.2)]))
            }
            if let address, let test = last.wholeMatch(of: /is there (.+)/.ignoresCase()) {
                return subject(String(test.1), address:address, choices:nil)
            }
            if address == nil,
               let test = last.wholeMatch(of: /does ([a-z0-9 _-]{1,96}?) (?:have|contain) (.+)/.ignoresCase()) {
                return subject(String(test.2), address:String(test.1), choices:nil)
            }
        }
        // Bind the explicit list before looking up a localized column.
        // A record noun is either generic or must agree with that list.
        guard let scope = first.wholeMatch(of:
            /(\p{Han}{1,32}?)[里中](有(?:没有)?)?(?:标题(?:为|是)|题为|名为|叫)\s*(.+?)\s*的(\p{Han}{1,32}?)(?:的(\p{Han}{1,24})是什么)?/),
              let title = literal(scope.3) else { return nil }
        var owner = String(scope.1)
        // Accept a generic container after a signed component noun only
        // within this locative. An exact competing label vetoes shortening.
        if let container = owner.wholeMatch(of: /(\p{Han}+?)(?:清单|列表)/) {
            let base = String(container.1)
            if lists.contains(where: { $0.localListNoun == base }) {
                guard !lists.contains(where: { $0.localListNoun == owner || $0.hasListName(owner) }) else {
                    return .conflict
                }
                owner = base
            }
        }
        let kind = String(scope.4)
        if let test = scope.2, parts.count == 1, scope.5 == nil {
            guard test == "有没有" || kind.hasSuffix("吗") else { return nil }
            let noun = kind.replacing(/吗$/,with:"").replacing(/^那一(?:项|条|个)$/,with:"条目")
            guard noun == owner || ["记录","条目"].contains(noun) else { return .conflict }
            return .bound(Self(source:.localized(owner), title:title, presence:true))
        }
        guard scope.2 == nil else { return nil }
        let field: Substring
        if parts.count == 1, let column = scope.5 { field = column }
        else if parts.count == 2, scope.5 == nil,
                let output = last.wholeMatch(of: /(\p{Han}{1,24})是什么/) { field = output.1 }
        else { return nil }
        guard kind == owner || ["记录","条目"].contains(kind) else { return .conflict }
        return .bound(Self(source:.localized(owner), title:title, column:String(field)))
    }

    private static func englishScalar(_ phrase: String) -> Resolution? {
        let body = phrase.replacing(/^(?:(?:could|can|would) you |please )/.ignoresCase(), with:"")
        if let alternatives = body.wholeMatch(of: /is (.+) ([a-z_-]+) or ([a-z_-]+)/.ignoresCase()) {
            let domain = Set([alternatives.2.lowercased(), alternatives.3.lowercased()])
            guard domain.count == 2 else { return .conflict }
            return subject(String(alternatives.1), address:nil, choices:domain)
        }
        var address: String?
        var query = body
        if let scope = body.wholeMatch(of: /(?:check|open|look in) (.+?) and (.+)/.ignoresCase()) {
            address = String(scope.1)
            query = String(scope.2)
        }
        let action = query.replacing(/^(?:check|see|confirm) (?:whether|if)[ ]/.ignoresCase(), with:"")
        // Inverted yes/no form. The same subject must still identify
        // its collection, exact literal and optional address.
        if let question = action.wholeMatch(of: /does (.+) exist/.ignoresCase()) {
            return subject(String(question.1), address:address, choices:nil)
        }
        guard let ask = action.wholeMatch(of: /(?:is there|there(?: is|['’]s)|do (?:I|we) have|see) (?:actually )?(.+)/.ignoresCase()) else { return nil }
        // "There is ..." on its own states a fact. A quoted example cannot
        // provide an action either.
        if query == action && action.contains(/^there\b/.ignoresCase()) { return nil }
        if query == action && action.contains(/^see[ ]/.ignoresCase()) && body == phrase { return nil }
        return subject(String(ask.1), address:address, choices:nil)
    }

    private static func subject(_ text: String, address: String?, choices: Set<String>?) -> Resolution? {
        guard let item = text.wholeMatch(of: /(?:a|an|the) ([a-z_-]+) (?:called|named|titled) (.+?)(?: (?:in|on) (.+))?/.ignoresCase()),
              let title = literal(item.2) else { return nil }
        let kind = item.1.lowercased()
        var source: Source = .collection(kind)
        if let label = item.3.map(String.init) ?? address {
            guard item.3 == nil || address == nil else { return .conflict }
            // Only a complete possessive + list construction is a wrapper.
            // "X's list" and arbitrary provider prefixes remain part of the name.
            let name: String
            if let wrapped = label.wholeMatch(of: /(?:my|the) ([a-z0-9 _-]+) (?:list|table)/.ignoresCase()) {
                name = String(wrapped.1)
            } else { name = label }
            source = .named([name],kind:["item","entry","record"].contains(kind) ? nil : kind)
        }
        return .bound(Self(source:source,title:title,presence:choices == nil,choices:choices))
    }

    private static func localizedScalar(_ parts: [String], lists: [ComponentContextRead]) -> Resolution? {
        guard parts.count <= 2, var action = parts.last else { return nil }
        let nouns = lists.compactMap(\.localListNoun)
        var owner: String?
        var excluded: String?
        let intro = /(?:请|帮我|我想)?(?:确认|查|看)(?:一下|看|查)?/
        if parts.count == 2, parts[0].wholeMatch(of:intro) == nil {
            let prefix = parts[0]
            if let location = prefix.wholeMatch(of: /在(.+?)[里中]|(?:打开|查看)(.+?)列表(?:看看)?/) {
                owner = (location.1 ?? location.2).map(String.init)
            } else if let veto = prefix.wholeMatch(of: /(?:不用|不要|别)(?:看|查)(.+)/) {
                excluded = String(veto.1)
                guard nouns.contains(String(veto.1)) else { return .conflict }
            } else { return nil }
        }
        let commanded = action.prefixMatch(of:intro)
        if let commanded { action = String(action[commanded.range.upperBound...]) }
        if let prefix = action.prefixMatch(of: /(?:在)?(\p{Han}{1,32}?)[里中](?=有没有)/) {
            guard owner == nil else { return .conflict }
            owner = String(prefix.1)
            action = String(action[prefix.range.upperBound...])
        }
        let existence = action.hasPrefix("有没有")
        if existence { action.removeFirst(3) }
        else if commanded == nil { return nil }

        guard let subject = action.wholeMatch(of: /(?:一[份个张篇条项])?(?:标题(?:为|叫|是)|名为|名叫|叫)\s*(.+?)\s*的(.*)/),
              let title = literal(subject.1) else { return nil }
        let suffix = String(subject.2)
        let field: String?
        if existence {
            let noun = suffix.replacing(/吗$/,with:"")
            if !noun.isEmpty, !["记录","条目"].contains(noun) {
                guard owner == nil || owner == noun else { return .conflict }
                owner = noun
            }
            field = nil
        } else {
            let matches = Set(nouns.filter { suffix.hasPrefix($0) })
            guard matches.count == 1, let noun = matches.first,
                  let output = suffix.dropFirst(noun.count).wholeMatch(of: /(?:的|(?:目前|现在)?是什么)(\p{Han}{1,24})/) else { return .conflict }
            owner = noun
            field = String(output.1)
        }
        guard let noun = owner, noun != excluded, nouns.contains(noun) else { return .conflict }
        return .bound(Self(source:.localized(noun),title:title,presence:existence,column:field))
    }
}
