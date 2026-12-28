import AidesCore
import Foundation

/// A bounded view of original lines. Never synthesize a value, authorize
/// an operation, or infer a completed action from a conversation.
struct TaskContext {
    static let limit = 128
    static let budget = 3072
    static let nearbyTurns = 24
    static let nearbyUserBytes = 24_000
    struct Quote {
        let original: Message
        let text: String
        let score: Int
        var position = "task"
        var relation: DecisionRelation?

        func label(dated: Bool) -> String {
            let origin = HistoryExcerpt.label(for: original, partial: text != original.text, dated: dated)
            return origin + (relation.map { " · " + $0.rawValue } ?? "")
        }
    }
    var quotes = [Quote]()
    var compactDecision = [Quote]()
    var decisionGroup = Set<UUID>()
    var retained = Set<UUID>()
    var suppressed = Set<UUID>()
    var clarify = false
    var acknowledgement: UUID?

    private enum Line {
        case boundary(String), rule, choice, field(String), correction(String)
    }

    private static func matches(_ text: String, _ expression: String) -> Bool {
        text.range(of: expression, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func endsScope(_ text: String) -> Bool {
        matches(text, #"^\s*(?:请)?(?:换个?话题|换题|取消|撤回|结束任务|任务已完成|不做了|新任务|(?:cancel|revoke|new (?:task|topic)|switch to|task complete)\b)"#)
    }

    static func startsScope(_ text: String) -> Bool {
        endsScope(text) || matches(text, #"^\s*(?:任务|目标|账户|账号|对象|task|goal|account|object)\s*[:：]"#)
    }

    private static func choice(_ text: String) -> Bool {
        matches(text, #"第\s*[一二三四五六七八九十\d]+\s*[个项款种条套]|\b(?:first|second|third|option (?:one|two|\d+))\b"#)
    }

    private static func lines(_ text: String) -> [(Line, String)] {
        guard text.utf8.count <= 8192,
              text.contains(":") || text.contains("：") || choice(text) ||
                matches(text, #"改[为成]|换成|调整为|现在是|^(?:please )?(?:change|set|update)\b"#),
              !matches(text, #"^\s*(?:引用|引文|原文|摘录|转发|检查清单|原来|曾经|据说|如果|假设|[>“「『"]|(?:if|suppose|quote|example|checklist|originally|previously|imported)\b)|\x60{3}"#)
        else { return [] }
        var result = [(Line, String)]()
        for raw in text.split(whereSeparator: \.isNewline).prefix(96) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.contains("?"), !line.contains("？"),
                  !matches(line, #"^[-*>“「『"]|原来是|原本是|\b(?:used to be|originally)\b"#) else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: { $0 == ":" || $0 == "：" })
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let labeled = parts.count == 2 && !parts[1].isEmpty
            if labeled && ["任务","目标","对象","账户","账号","task","goal","account","object"].contains(key) {
                result.append((.boundary(["任务","目标","task","goal"].contains(key) ? "task" : "object"), line))
            } else if labeled && ["限制","约束","禁止","范围","要求","待办","待定","constraint","constraints","scope","pending","requirements"].contains(key) {
                result.append((.rule, line))
            } else if labeled && ["选择","决定","选定","choice","decision"].contains(key) ||
                        matches(line, #"^(?:就)?(?:按|采用|选用?|使用|是|不含|排除|choose |use |take |exclude )"#) && choice(line) {
                result.append((.choice, line))
            } else {
                let edit = labeled && ["更正","更新","修改","correction","update"].contains(key)
                let value = edit ? parts[1].trimmingCharacters(in: .whitespaces) : line
                let normalized = value.lowercased().replacingOccurrences(of: #"^(?:(?:please )?(?:change|set|update) (?:the )?|(?:请)?[把将])"#, with:"", options:.regularExpression)
                if let separator = normalized.range(of: #"改为|改成|换成|调整为|现在是| (?:to|is now) "#, options: .regularExpression),
                   edit || matches(value, #"改[为成]|换成|调整为|现在是|^(?:please )?(?:change|set|update)\b"#) {
                    let field = normalized[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
                    if !field.isEmpty && field.count <= 28 { result.append((.correction(field), line)) }
                } else if labeled && key.count <= 28 && key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }) {
                    result.append((.field(key), line))
                }
            }
        }
        // A preamble can be the actual request (for example, to edit
        // the text below). Never extract its embedded task or decision
        // without that context. A short original fits as one unit, and
        // an oversized one is omitted by the usual quote budget.
        if let first = result.first, !text.drop(while: \.isWhitespace).hasPrefix(first.1) {
            let hasAnchor = result.contains { kind, _ in
                if case .field = kind { return false }
                return true
            }
            return hasAnchor ? [(.boundary("framed"), text)] : []
        }
        return result
    }

    static func hasChoice(_ text: String) -> Bool {
        lines(text).contains { if case .choice = $0.0 { true } else { false } }
    }

    // Omit uncertain old fields from the excerpt. Only the user's original
    // words describe what was cancelled, including previously unstated parts.
    private static func partialWithdrawal(_ text: String, in prior: ArraySlice<[Message]>) -> Set<String>? {
        guard text.utf8.count <= 320, RecallPolicy.direct(text) == text,
              let match = text.lowercased().wholeMatch(of: /\s*(?:请)?(?:取消|撤回|cancel |revoke )([\p{L}\d -]{1,40})[，,。.！!]\s*(.+)/),
              matches(String(match.2), #"^(?:其[他余]|仍|保留|keep |leave )"#),
              !matches(String(match.2), #"取消|撤回|(?:cancel|revoke)\b|[?？]"#) else { return nil }
        let target = match.1.trimmingCharacters(in:.whitespaces)
        let remainder = String(match.2)
        guard !target.isEmpty, !matches(target, #"所有|整个|全部|任务|\b(?:all|entire|everything|task|job)\b"#) else { return nil }
        for pair in prior.reversed() {
            let user = pair[0]
            guard user.text.utf8.count <= 8192, !endsScope(user.text) else { break }
            let entries = lines(user.text)
            let scopes = entries.filter { if case .boundary = $0.0 { true } else { false } }
            guard let scope = scopes.first else { continue }
            guard scopes.count == 1, !scope.1.lowercased().contains(target) else { return nil }
            let fields = entries.compactMap { entry, line -> (key:String,value:String)? in
                guard case .field(let key) = entry, let colon = line.firstIndex(where:{ ":：".contains($0) }) else { return nil }
                let value = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces).lowercased()
                return (key,value)
            }
            let keys = Set(fields.map(\.key))
            guard !keys.isEmpty, keys.count == fields.count else { return nil }
            let exact = fields.filter { $0.key == target || $0.value == target }
            if !exact.isEmpty { return exact.count == 1 ? [exact[0].key] : nil }
            // An explicit reference to an unchanged field stands on its
            // own, even if the removed option was never in the transcript.
            if matches(remainder, #"^(?:仍(?:照|按)原|保留原|keep (?:the )?original )"#) {
                let pinned = keys.filter { remainder.contains($0) }
                return pinned.count == 1 ? keys.subtracting(pinned) : nil
            }
            guard matches(remainder,#"^(?:其[他余]不变|keep the rest|leave the rest unchanged)[。.!！]*$"#),
                  let head = target.split(separator:" ").first, head.count >= 3, head.count < target.count else { return nil }
            let possible = fields.filter { $0.value.split(separator:" ").first == head }
            return possible.count == 1 ? [possible[0].key] : nil
        }
        return nil
    }

    static func continues(_ text: String) -> Bool {
        guard text.utf8.count <= 2048 else { return false }
        return matches(text, #"继续|接着|往下|下一步|剩下的|其他不变|\b(?:continue|resume|go on|next step|keep the rest)\b"#)
    }

    /// Distinguish a reference within a continuation from a request to
    /// retrieve a source. This never changes access after discovery starts.
    static func continuesWithoutRead(_ text: String) -> Bool {
        continues(text) && !matches(text, #"查|找|搜|核对|回顾|检索|工作区|领域|\b(?:search|recall|find|look up|check|verify|workspace)\b"#)
    }

    static func dated(_ question: String) -> Bool {
        matches(question, #"今天|昨天|截至|实时|\b(?:today|yesterday|as of|live status)\b"#)
    }

    static func historical(_ question: String) -> Bool {
        // A time qualifier alone does not name an earlier exchange. Keep
        // dates in the evidence labels, but only allow a gap crossing for
        // a specific past reference, not "as of now" or a bare "as of".
        matches(RecallPolicy.direct(question), #"回看|一开始|最初|原来|当时|历史|\b(?:original|originally|previously|initially|look back|history|first (?:list|menu|message|round|version))\b"# +
                #"|截至\s*(?:\d|[一二三四五六七八九十]+[年月日]|昨|上[周月年])|\bas of (?:yesterday|last (?:week|month|year)|(?:[a-z]+\s+)?\d+)\b"#)
    }

    static func recalls(_ question: String) -> Bool {
        matches(question, #"上次|之前|回顾|earlier|last time|previous|recall|remember"#)
    }

    static func asksCurrent(_ question: String) -> Bool {
        matches(question, #"当前|现在|现用|最新|现行|目前|有效|\b(?:current|currently|latest|now|active|in force)\b"#)
    }

    /// A declared field and its explicit revision can stand on the user's
    /// own words. An ordinal, a proposal or an embedded example cannot.
    static func authoredRevision(_ question: String, turns: ArraySlice<[Message]>) -> [Message] {
        guard question.utf8.count <= 2048, turns.count >= 2,
              turns.suffix(2).contains(where: { $0[1].text.utf8.count > 768 }),
              !historical(question), !choice(question), continues(question) || asksCurrent(question)
        else { return [] }
        var edits = Set<String>()
        var users = [Message]()
        for pair in turns.suffix(6).reversed() {
            let text = pair[0].text
            guard text.utf8.count <= 512, !choice(text), !text.contains(/[?？]/),
                  !matches(text, #"前一个|后一个|上一[款种项个]|下一[款种项个]|\b(?:former|latter)\b"#) else { return [] }
            let parsed = lines(text)
            guard !parsed.isEmpty, parsed.map(\.1).joined(separator: "\n") == text else { return [] }
            users.append(pair[0])
            if case .boundary("task") = parsed[0].0 {
                guard !edits.isEmpty else { return [] }
                var declared = Set<String>()
                for entry in parsed.dropFirst() {
                    guard case let .field(name) = entry.0, declared.insert(name).inserted else { return [] }
                }
                return edits.isSubset(of: declared) ? Array(users.reversed()) : []
            }
            for entry in parsed {
                guard case let .correction(name) = entry.0 else { return [] }
                edits.insert(name)
            }
        }
        return []
    }

    /// An unnamed undo needs consecutive changes to one field. An
    /// explicitly named field can be interleaved only with direct edits
    /// of other fields from that same, unambiguous declaration.
    static func fieldVersions(in turns: ArraySlice<[Message]>, named: String? = nil)
        -> (field: String, users: [Message])? {
        var changes = Set<String>()
        var users = [Message]()
        for pair in turns.suffix(5).reversed() {
            let user = pair[0]
            guard user.text.utf8.count <= 512, RecallPolicy.direct(user.text) == user.text else { return nil }
            let entries = lines(user.text)
            guard let first = entries.first, entries.map(\.1).joined(separator: "\n") == user.text else { return nil }
            users.append(user)
            if case .boundary("task") = first.0 {
                guard let field = named ?? changes.first, changes.contains(field) else { return nil }
                var declared = Set<String>()
                for entry in entries.dropFirst() {
                    guard case let .field(name) = entry.0, declared.insert(name).inserted else { return nil }
                }
                return changes.isSubset(of: declared) ? (field, Array(users.reversed())) : nil
            }
            guard entries.count == 1, case let .correction(name) = first.0,
                  named != nil || changes.isEmpty || changes.contains(name),
                  !matches(user.text, #"[,，;；]|如果|假设|\b(?:if|unless|when)\b"#) else { return nil }
            changes.insert(name)
        }
        return nil
    }

    /// A broken adjacency still allows an independently named saved fact.
    /// Require a subject in the current question, never in a retrieved hint.
    static func namesFact(_ question: String, topic: String, value: String) -> Bool {
        guard question.utf8.count <= 2048, !continues(question), !choice(question), !recalls(question) else { return false }
        return HistoryQuery(question).factScore(topic:topic,value:value) > 0
    }

    // A standalone ordinal is evidence only in a local reply, never a
    // decision for planning. Require the complete answer, not a mention.
    private static func shortOrdinal(_ text: String) -> Bool {
        guard text.utf8.count <= 96 else { return false }
        return matches(text, #"^\s*(?:第\s*[一二三123]\s*[个项款种条套]|[前后]一个|"# +
            #"(?:(?:i(?:['’]ll| will)? )?(?:go with|pick) )?(?:the )?(?:(?:first|second|third)(?: one)?|option (?:one|two|three|[123])))[。.!！]?\s*$"#)
    }

    static func adjacentOrdinal(_ answer: Message, reply: Message) -> Bool {
        guard shortOrdinal(reply.text), adjacentResponse(answer, reply: reply) else { return false }
        let list = RecallPolicy.direct(answer.text)
        guard matches(list, #"(?:第[一1]|\bfirst\b|\b1[.)])[^，,。.;；\n]+[，,。.;；\n]\s*(?:第[二2]|\bsecond\b|\b2[.)])"#)
        else { return false }
        return !matches(reply.text, #"第[三3]|\b(?:third|three|3)\b"#) ||
            matches(list, #"第[三3]|\bthird\b|\b3[.)]"#)
    }

    /// A missing exchange breaks adjacency. Only the contiguous checked
    /// local suffix may contribute a choice or an update.
    static func select(_ question: String, turns: ArraySlice<[Message]>, recent: Set<UUID>,
                       hits: Set<UUID>, gap: Bool) -> Self {
        var result = Self()
        guard gap || !turns.isEmpty else { return result }
        guard question.utf8.count <= 2048 else { return gap ? Self(suppressed: hits, clarify: true) : result }
        let query = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if historical(query) && !continuesWithoutRead(query) { return result }
        if gap { return Self(suppressed: hits, clarify: true) }
        // A bare directional follow-up can refer to the immediately
        // preceding continuation. Do not infer this from punctuation,
        // a newly named subject or turns on the far side of a gap.
        let continuing = continues(query) || (turns.last.map { continues($0[0].text) } == true &&
            matches(query, #"^(?:(?:接|往|向)(?:下|后|前)(?:来|走|面)?(?:呢|怎么做)?|(?:what(?:'s| is)? )?next|then what)[？?。.!！]*$"#))
        let present = asksCurrent(query)
        let picking = matches(query, #"^(?:就)?(?:按|选|采用|用|第|(?:take|use|choose|pick|the)\b)"#) &&
            (choice(query) || matches(query, #"最后|上一个|\blast (?:one|choice|option)\b"#))
        let window = turns.suffix(limit)
        let stopping = endsScope(query)
        let withdrawal = stopping ? partialWithdrawal(query,in:window) : nil
        let current = lines(query)
        if (stopping && withdrawal == nil) || current.contains(where: { if case .boundary = $0.0 { true } else { false } }) || picking {
            return Self(suppressed: hits)
        }
        let edits = current.compactMap { kind, _ -> String? in
            if case let .correction(key) = kind { return key }
            return nil
        }
        let focused = continuing || withdrawal != nil || !edits.isEmpty || matches(query, #"^(?:更正|correction\b)"#) || present
        var relevant = !present || continuing || !edits.isEmpty
        guard focused || !hits.isEmpty else { return result }

        var changed = withdrawal ?? Set(edits)
        var remaining = budget
        var anchored = false
        var picked = false
        var fields = Set<String>()
        func include(_ message: Message, _ text: String, _ score: Int) {
            guard !text.isEmpty else { return }
            if recent.contains(message.id) { result.retained.insert(message.id); return }
            guard text.utf8.count <= remaining,
                  result.quotes.count < 6, !result.quotes.contains(where: { $0.original.id == message.id }) else { return }
            remaining -= text.utf8.count
            result.quotes.append(Quote(original: message, text: text, score: score))
        }
        for i in window.indices.reversed() {
            let pair = window[i]
            let user = pair[0]
            guard user.text.utf8.count <= 8192 else { break }
            let entries: [(Line,String)]
            if endsScope(user.text) {
                guard focused, let omitted = partialWithdrawal(user.text,in:window[..<i]) else {
                    if focused { result.suppressed.formUnion(hits) }
                    break
                }
                changed.formUnion(omitted)
                include(user,user.text,10)
                result.suppressed.formUnion(pair.map(\.id))
                continue
            } else {
                if !focused && !hits.contains(user.id) { continue }
                if continuing, !picked, shortOrdinal(user.text) {
                    // The newest answer blocks fallback to an older menu.
                    // Preserve all three originals together or none of them.
                    guard i > window.startIndex, !endsScope(window[i - 1][0].text),
                          window[i - 1][0].text.utf8.count <= 1024,
                          adjacentOrdinal(window[i - 1][1], reply: user) else {
                        result.suppressed.formUnion(hits)
                        break
                    }
                    let required = (window[i - 1] + [user]).filter { !recent.contains($0.id) }
                    guard required.count + result.quotes.count <= 6,
                          required.reduce(0, { $0 + $1.text.utf8.count }) <= remaining else { break }
                    entries = [(.choice, user.text)]
                } else {
                    entries = lines(user.text)
                }
            }
            guard !entries.isEmpty else { continue }
            // A keyword match alone never volunteers the rest of a task.
            if !focused {
                let rules = entries.compactMap { kind, line -> String? in
                    guard case .rule = kind, ContextBuilder.score(query, in: line) >= 2 else { return nil }
                    return line
                }
                if !rules.isEmpty && user.text.count > 350 {
                    include(user, rules.joined(separator: "\n…\n"), 6)
                    if result.quotes.last?.original.id == user.id { result.suppressed.insert(user.id) }
                }
                continue
            }
            var kept = [String]()
            var boundaries = Set<String>()
            var score = 6
            var needsDefinition = false
            for (kind, line) in entries.reversed() {
                switch kind {
                case .boundary(let scope):
                    // Ambiguous account tables require the original, never a
                    // merge across rows, even when the field names coincide.
                    guard boundaries.insert(scope).inserted else { return Self(suppressed: hits) }
                    anchored = true
                case .rule: anchored = true
                case .choice:
                    guard !picked else { continue }
                    picked = true
                    needsDefinition = true
                    anchored = true
                    score = 9
                case .field(let key):
                    if present && query.lowercased().contains(key) { relevant = true }
                    guard !changed.contains(key), fields.insert(key).inserted else { continue }
                case .correction(let key):
                    if present && query.lowercased().contains(key) { relevant = true; anchored = true }
                    guard changed.insert(key).inserted else { continue }
                    score = 10
                }
                kept.append(line)
            }
            let contiguous = kept.reversed().joined(separator: "\n")
            let text = user.text.contains(contiguous) ? contiguous : kept.reversed().joined(separator: "\n…\n")
            include(user, text, score)
            result.suppressed.formUnion(pair.map(\.id))
            if needsDefinition, i > window.startIndex, !endsScope(window[i - 1][0].text),
               recent.contains(user.id) || result.quotes.contains(where: { $0.original.id == user.id }) {
                // Preserve adjacency and both roles even for unnumbered options.
                // Never search further back for a more plausible definition.
                for message in window[i - 1].reversed() where message.text.utf8.count <= 1024 {
                    include(message, message.text, 8)
                    result.suppressed.insert(message.id)
                }
            }
            if !boundaries.isEmpty {
                if continuing { result.suppressed.formUnion(hits) }
                break
            }
        }
        if !relevant { return Self() }
        if focused && !anchored { result.quotes.removeAll(); result.retained.removeAll() }
        result.quotes.reverse()
        return result
    }
}

extension TaskContext {
    /// A short acknowledgement can repeat the topic in the language of
    /// the question without repeating the fact. Use it only to locate
    /// its own original pair. It cannot authenticate a value or action.
    mutating func retainMatchedExchange(_ question: String, in history: ChatHistory,
                                        recent: Set<UUID>, ranked: [UUID]) {
        guard !clarify, question.utf8.count <= 512, recent.count > 8 || !ranked.isEmpty,
              !Self.continues(question), !Self.startsScope(question) else { return }
        let subject = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
        guard subject.searchTerms.count >= 2, !subject.hasIdentifier else { return }
        if !ranked.isEmpty, question.contains(where: { "?？".contains($0) }),
           !Self.historical(question), !Self.hasChoice(question) {
            retainEarlierThread(subject, in: history, recent: recent, ranked: ranked)
        }
        let occupied = Set(quotes.map(\.original.id)).union(suppressed).union(retained)
        let turns = history.taskTurns
        let chinese = question.unicodeScalars.contains { $0.properties.isIdeographic }
        let verified = Set(history.revisionOriginals.map(\.id))
        var linked: [(index: Int, score: Int)] = []
        var bestRecent: (index: Int, score: Int)?
        for i in turns.indices.reversed() {
            let user = turns[i][0], reply = turns[i][1]
            guard user.text.utf8.count <= 512, reply.text.utf8.count <= 768,
                  !occupied.contains(user.id), !occupied.contains(reply.id),
                  !ranked.contains(user.id), let grant = history.localPairs[user.id], grant.reply == reply.id else { continue }
            if grant.derived {
                guard verified.contains(user.id) else { continue }
            } else {
                guard recent.contains(user.id), recent.contains(reply.id),
                      !history.restrictedIDs.contains(reply.id) else { continue }
            }
            var terms = [String]()
            let score = subject.score(RecallPolicy.direct(reply.text), matches:&terms)
            let strong = terms.count >= 3 || terms.filter({ $0.count >= 4 }).count >= 2
            if grant.derived {
                // A bilingual acknowledgement may be the only place the
                // subject was repeated in the question's language. It can
                // locate its own checked user statement, never supply a fact.
                let direct = RecallPolicy.direct(user.text)
                if !strong {
                    guard terms.count == 2, terms.allSatisfy({ $0.count >= 3 }) else { continue }
                    var shared = [String]()
                    _ = subject.score(direct, matches: &shared)
                    guard Set(terms).isSubset(of: shared) else { continue }
                }
                let mixed = chinese
                    ? direct.contains(/[a-zA-Z]{3,}\s+[a-zA-Z]{3,}/)
                    : direct.unicodeScalars.contains { $0.properties.isIdeographic }
                if mixed { linked.append((i, score)) }
            } else if score > (bestRecent?.score ?? 0) {
                // In the recent window there is no ranked excerpt. A single
                // shared word is only a cue if it also occurs in a stronger
                // earlier user statement and the reply bridges languages.
                let localized = chinese != user.text.unicodeScalars.contains(where: { $0.properties.isIdeographic })
                let bridge = !strong && localized && terms.count == 1 &&
                    (terms[0].count >= 4 || terms[0].unicodeScalars.first?.properties.isIdeographic == true) &&
                    turns[..<i].suffix(Self.nearbyTurns).contains { prior in
                    guard prior[0].text.utf8.count <= 512, recent.contains(prior[0].id) else { return false }
                    var overlap = [String]()
                    _ = subject.score(RecallPolicy.direct(prior[0].text), matches: &overlap)
                    return overlap.count >= 2 && overlap.contains(terms[0])
                }
                if strong || bridge { bestRecent = (i,score) }
            }
        }
        for match in linked.sorted(by: { $0.score > $1.score }).prefix(2) {
            let user = turns[match.index][0]
            if recent.contains(user.id) {
                retained.insert(user.id)
            } else if quotes.count < 6,
                      quotes.reduce(0, { $0 + $1.text.utf8.count }) + user.text.utf8.count <= Self.budget {
                quotes.append(.init(original:user, text:user.text, score:8, position:"task/revision"))
            }
        }
        if let i = bestRecent?.index, !turns[i...].contains(where: { Self.startsScope($0[0].text) }) {
            if retained.isEmpty { acknowledgement = turns[i][0].id }
            retained.insert(turns[i][0].id)
        }
        var room = Self.budget - quotes.reduce(0) { $0 + $1.text.utf8.count }
        // Pair by the selected source itself, independently of the size
        // of the task-state window or the length of intervening answers.
        var added = 0
        for id in ranked where !occupied.contains(id) {
            guard quotes.count < 6, added < 2 else { break }
            guard let user = history.original(forSelectedReply: id),
                  !ranked.contains(user.id), !occupied.contains(user.id), !recent.contains(user.id),
                  user.text.utf8.count <= room else { continue }
            // A short statement can be the correction in another language.
            // An unrelated question is not evidence simply because its
            // answer happened to mention this subject.
            if user.text.contains(where: { "？?".contains($0) }),
               subject.score(RecallPolicy.direct(user.text)) == 0 { continue }
            quotes.append(.init(original:user, text:user.text, score:8, position:"task/origin"))
            room -= user.text.utf8.count
            added += 1
        }
        // Complete one already selected exchange, even if a prior pairing
        // has already supplied the request or the unverified answer.
        guard !Self.historical(question), !Self.hasChoice(question) else { return }
        var replies = quotes.filter { $0.original.role == .assistant }.map { $0.original.id }
        if let i = bestRecent?.index { replies.append(turns[i][1].id) }
        for id in replies + ranked {
            guard let request = history.original(forSelectedReply: id),
                  let i = history.localPairs[id]?.slot, turns.indices.contains(i), turns.indices.contains(i + 1),
                  !Self.startsScope(request.text), RecallPolicy.direct(request.text) == request.text else { continue }
            let answer = turns[i][1], follow = turns[i + 1][0]
            guard Self.adjacentResponse(answer, reply: follow),
                  history.original(forSelectedReply: turns[i + 1][1].id)?.id == follow.id,
                  RecallPolicy.direct(follow.text) == follow.text else { continue }
            // A short answer or a direct reference can reject or qualify a
            // proposal. Proximity alone says nothing about acceptance.
            switch DecisionResponse(follow.text) {
            case .adopt?, .reply?: break
            case nil where follow.text.contains(/^(?:(?i:yes|no|ok(?:ay)?|(?:that|this) \p{L}+)[,.!]|(?:好[的啊]?|[这那]个)[，。！])/): break
            default: continue
            }
            var asked = [String](), offered = [String]()
            _ = subject.score(request.text, matches: &asked)
            _ = subject.score(RecallPolicy.direct(answer.text), matches: &offered)
            guard subject.strongTopic(in: Set(asked).intersection(offered)) else { continue }
            retain([(request, nil), (answer, nil), (follow, nil)], in: history, recent: recent)
            break
        }
    }

    /// Even when the chat fits the byte cap, the actual template can be
    /// smaller. Tag already accepted pairs for the existing removal order.
    /// This never authorizes a history lookup or copies text into a block.
    static func recentEvidence(_ question: String, recent: [Message], related: [UUID],
                               history: ChatHistory? = nil, revisionsOnly: Bool = false,
                               alongsideEarlier: Bool = false,
                               background: (UUID) -> Void = { _ in }) -> Set<UUID> {
        guard recent.count > 8, question.utf8.count <= 1024, !continues(question),
              !endsScope(question), !hasChoice(question),
              question.contains(where:{ "?？".contains($0) }) || recalls(question) || historical(question) ||
              recent.contains(where: { $0.role == .user && $0.text.utf8.count > 1200 })
        else { return [] }
        if alongsideEarlier, historical(question) { return [] }
        let subject = recentSubject(question)
        var hits = [(index:Int,score:Int)]()
        // Compare the linked originals as a unit with other hits. An
        // incidental field in another turn cannot take the middle slot.
        func revision(endingAt end: Int) -> Set<UUID>? {
            guard let history, end >= 2, end + 1 < recent.count,
                  revisitsEdit(recent[end-2].text, recent[end].text),
                  !historical(question), !startsScope(question) else { return nil }
            let allowed = Set(recent.map(\.id))
            // A named revision can itself start the pair. Do not let it
            // authorize a search behind the withdrawal.
            for i in [end-4, end-2] where i >= 0 {
                var theme = [String]()
                let score = subject.score(recent[i].text, matches: &theme)
                let later = hits.filter { $0.index > end && $0.score >= score }
                guard later.count <= 1, later.first.map({ $0.score == score }) ?? true,
                      let thread = linkedThread(subject, in: history, recent: allowed,
                                                selected: [recent[i].id], earlier: false),
                      thread.first?.first?.id == recent[i].id, thread.last?.first?.id == recent[end].id else { continue }
                var group = Set(thread.map { $0[0].id })
                if let tie = later.first {
                    // A later note can repeat the title without mentioning
                    // the changed field. Keep both complete accounts only
                    // for the same strong subject under the shared reserve.
                    let next = recent[tie.index], answer = recent[tie.index + 1]
                    var words = [String]()
                    _ = subject.score(RecallPolicy.direct(next.text), matches: &words)
                    guard subject.strongTopic(in: theme), Set(words) == Set(theme),
                          history.original(forSelectedReply: answer.id)?.id == next.id,
                          let slot = history.localPairs[recent[end].id]?.slot, history.currentTopic(follows: slot),
                          thread.joined().reduce(0, { $0 + $1.text.utf8.count }) +
                            next.text.utf8.count + answer.text.utf8.count <= budget else { continue }
                    group.insert(next.id)
                }
                return group
            }
            return nil
        }
        for i in stride(from:recent.count-2,through:max(0,recent.count-2*limit),by:-2) {
            let user = recent[i]
            guard user.role == .user, recent[i+1].role == .assistant else { break }
            if endsScope(user.text) && !historical(question) {
                // A specific retraction refers to the preceding edit. A
                // scope switch still cuts off every preceding candidate.
                guard case .undo? = DecisionResponse(user.text) else {
                    // Never give priority to an isolated, possibly cancelled
                    // anchor. Only a complete, consecutive group ending at
                    // this very withdrawal may qualify. Stop the search here.
                    guard let group = revision(endingAt: i) else { break }
                    return group
                }
            }
            let cost = user.text.utf8.count + recent[i+1].text.utf8.count
            guard cost <= budget else { continue }
            var words = [String]()
            let score = subject.score(user.text,matches:&words)
            // Use scores we already computed. After a concrete subject is
            // found, a large unrelated note with a brief acknowledgement
            // can yield space before a short exchange in another language.
            // Never nominate the latest exchange or a recalled original.
            if cost > 1200, i + 2 < recent.count, words.isEmpty, score == 0,
               recent[i+1].text.utf8.count <= 96, !related.contains(user.id),
               subject.score(recent[i+1].text) == 0 {
                background(user.id)
            }
            if alongsideEarlier {
                guard let history, let pair = history.localPairs[user.id], pair.reply == recent[i+1].id,
                      !pair.derived, !history.restrictedIDs.contains(pair.reply),
                      !user.text.contains(where: { "?？".contains($0) }),
                      subject.strongTopic(in: words), RecallPolicy.direct(user.text) == user.text else { continue }
            }
            // Keep a substantial original intact only with a matching identifier
            // or several terms. A long unrelated response is not an anchor.
            if cost > 1200 && score < 512 && (words.count < 3 || score < 6) { continue }
            if related.contains(user.id) || score >= 512 || (words.count >= 2 && score >= 4) {
                // With a named subject, field-only matches inside quotations
                // or on another object do not win their own fitting slot.
                // A linked replacement can still follow the exact anchor.
                if score < 512, subject.hasIdentifier, !historical(question),
                   (RecallPolicy.direct(user.text) != user.text || HistoryQuery(user.text).hasIdentifier) { continue }
                hits.append((i,related.contains(user.id) ? max(score,8) : score))
            }
        }
        let original = historical(question)
        // Preserve excerpts verbatim, but a subject found only inside a
        // quotation should not displace a direct mention of the same topic.
        if hits.count > 2, !subject.hasIdentifier, !original, !recalls(question) {
            for i in hits.indices {
                let user = recent[hits[i].index]
                guard !related.contains(user.id), user.text.contains(where: { "“‘「『《\"'`>".contains($0) }) else { continue }
                if subject.score(RecallPolicy.direct(user.text)) == 0 { hits[i].score = 1 }
            }
        }
        let ranked = hits.sorted {
            $0.score != $1.score ? $0.score > $1.score : (original ? $0.index < $1.index : $0.index > $1.index)
        }
        // The strongest direct user hit can itself be the revision.
        // A matching assistant aside does not outrank its adjacent undo.
        if let first = ranked.first,
           let group = revision(endingAt: first.index + 4) ?? revision(endingAt: first.index + 2) { return group }
        if revisionsOnly { return [] }
        var evidence = Set<UUID>()
        var room = budget
        for hit in ranked.prefix(2) {
            let i = hit.index
            var pair = [i]
            if i+3 < recent.count, adjacentResponse(recent[i+1],reply:recent[i+2]),
               amendment(recent[i+2].text) {
                // A quoted example alone cannot attach a later amendment.
                // Quoting just the value leaves the actual topic intact.
                let direct = RecallPolicy.direct(recent[i].text)
                var terms = [String]()
                let score = subject.score(direct, matches: &terms)
                if (direct == recent[i].text || score >= 512 || (terms.count >= 2 && score >= 4)),
                   amendment(RecallPolicy.direct(recent[i+2].text)) { pair.append(i+2) }
            }
            let extra = pair.filter { !evidence.contains(recent[$0].id) }
            let cost = extra.reduce(0) { $0 + recent[$1].text.utf8.count + recent[$1+1].text.utf8.count }
            guard cost <= room else { continue }
            room -= cost
            evidence.formUnion(extra.map { recent[$0].id })
        }
        return evidence
    }

    /// Trim whole, answer-heavy exchanges before spending the same space on
    /// several shorter decisions. Keep the last pair for immediate follow-ups,
    /// except for an explicit look back. Direct evidence outranks this order.
    static func longAnswers(_ recent: [Message], lookingBack: Bool = false) -> Set<UUID> {
        guard recent.count > 2 else { return [] }
        var ids = Set<UUID>()
        for i in stride(from: 0, to: recent.count - (lookingBack ? 1 : 2), by: 2) {
            let user = recent[i], answer = recent[i+1]
            guard user.role == .user, answer.role == .assistant else { return [] }
            if answer.text.utf8.count > max(256, 2 * user.text.utf8.count) { ids.insert(user.id) }
        }
        return ids
    }

    static func adjacentResponse(_ answer: Message, reply: Message, allowingRollback: Bool = false) -> Bool {
        let interval = reply.createdAt.timeIntervalSince(answer.createdAt)
        guard answer.role == .assistant, reply.role == .user, (0...86400).contains(interval),
              answer.text.utf8.count <= 768, reply.text.utf8.count <= 240,
              (allowingRollback || !endsScope(reply.text)), !reply.text.contains("?"), !reply.text.contains("？"),
              !lines(reply.text).contains(where: { if case .boundary = $0.0 { true } else { false } })
        else { return false }
        return true
    }

    /// An unnamed amendment has no keyword of its own. Only use a
    /// direct reference or an elliptical replacement in the next
    /// verified user turn. Preserve the entire line, including negation.
    static func amendment(_ text: String) -> Bool {
        guard text.utf8.count <= 240, !startsScope(text),
              !matches(text,#"^\s*(?:[“「『">]|如果|假设|(?:if|suppose|example|quote)\b)"#) else { return false }
        return matches(text,#"^\s*(?:(?:请|就)?(?:改[用成为]|换[成为]|采用|用(?:前|后)者)|(?:correction|(?:scratch|change|move|replace|cancel|use) (?:that|it|this)|use [^.!?]{1,48} instead)\b)"#) ||
            matches(text,#"(?:原定|原计划|刚才).{0,16}(?:错|改|取消|作废)|(?:写错|有误)[了，, ]{0,3}(?:改|换)|\b(?:the|that|it) (?:\w+ )?(?:was |is |has been )?cancelled\b"#)
    }

    /// Supplement at most two ordinary hits from the uninterrupted local
    /// suffix. No directory, search result, or planner gains these neighbours.
    mutating func recoverLocalHit(_ question: String, in history: ChatHistory, recent: Set<UUID>,
                                  ranked: [UUID], related: [UUID]) {
        // An extracted field may itself be superseded by a later explicit
        // rollback. In that case keep the original selection intact and only
        // allow the checked revision chain, never ordinary neighbours.
        let field = quotes.first?.original
        guard (quotes.isEmpty && suppressed.isEmpty) ||
                (quotes.count == 1 && field?.role == .user && !suppressed.isEmpty),
              !clarify, question.utf8.count <= 1024,
              history.taskTurns.count * 2 > recent.count, !Self.continues(question),
              !Self.endsScope(question), !Self.hasChoice(question) else { return }
        let match = HistoryQuery(question)
        let window = history.taskTurns.suffix(Self.nearbyTurns)
        var bytes = Self.nearbyUserBytes
        var candidates = [Int]()
        var headings = [String: [Int]]()
        let lookBack = Self.recalls(question) || Self.historical(question)
        for i in window.indices.reversed() {
            let user = window[i][0]
            bytes -= user.text.utf8.count
            guard bytes >= 0, !Self.endsScope(user.text) else { break }
            candidates.append(i)
            if user.text.utf8.count <= 128 {
                let title = user.text.lowercased().trimmingCharacters(in: .decimalDigits.union(.whitespacesAndNewlines))
                if !title.isEmpty { headings[title, default: []].append(i) }
            }
        }
        // Keep exact title queries. Repeated weak partial matches otherwise
        // waste the evidence share and cannot serve as an adjacency anchor.
        var noise = Set<Int>()
        for (title, indices) in headings where indices.count >= 3 && !question.lowercased().contains(title) {
            for i in indices where match.score(window[i][0].text) < 6 {
                noise.insert(i)
                if field == nil && ranked.contains(window[i][0].id) { suppressed.insert(window[i][0].id) }
            }
        }
        var anchors = [Int]()
        for id in related + ranked where anchors.count < 2 && !suppressed.contains(id) {
            guard let i = candidates.first(where: { window[$0].contains { $0.id == id } }),
                  !anchors.contains(i), history.localPairs[id]?.derived == false,
                  !history.restrictedIDs.contains(id), window[i][0].text.utf8.count <= 1024 else { continue }
            anchors.append(i)
        }
        // The only two substantive turns can be a referenced pair even
        // across repeated progress updates. A demonstrative cannot pick
        // among several topics or bridge a missing or derived turn.
        let substantive = candidates.reversed().filter { !noise.contains($0) }
        func paired(_ i: Int, _ j: Int) -> Bool {
            guard substantive.count == 2, substantive.first == i, substantive.last == j,
                  history.localPairs[window[j][0].id]?.derived == false,
                  !history.restrictedIDs.contains(window[j][0].id),
                  Self.adjacentResponse(window[i][1], reply: window[j][0]),
                  history.order[window[i][1].id].map({ $0 + 2 * (j - i) - 1 }) == history.order[window[j][0].id]
            else { return false }
            return Self.matches(window[j][0].text, #"^\s*(?:(?:这|那)(?:[两二三四五六七八九]|[2-9])|(?:these|those|both)\b)"#)
        }
        // A change of script can erase every lexical hit. Only an explicit
        // look-back with one compact, isolated exchange is a usable fallback.
        if anchors.isEmpty, ranked.allSatisfy(suppressed.contains), lookBack {
            let small = substantive.filter { i in
                window[i][0].text.utf8.count <= 512 && window[i][1].text.utf8.count <= 768
            }
            if let i = small.first, small.count <= 2, !recent.contains(window[i][0].id),
               history.localPairs[window[i][1].id]?.derived == false, !history.restrictedIDs.contains(window[i][1].id),
               Self.matches(question, #"\p{Han}"#) != Self.matches(window[i][0].text, #"\p{Han}"#),
               small.count == 1 || (small.last == i + 1 && Self.adjacentResponse(window[i][1], reply: window[i + 1][0])) ||
                paired(i, small[1]) {
                anchors.append(i)
            }
        }
        var space = Self.budget - (quotes.first?.text.utf8.count ?? 0)
        func keep(_ message: Message, position: String = "task", excerpt: String? = nil) {
            if recent.contains(message.id) { retained.insert(message.id); return }
            guard !ranked.contains(message.id), !quotes.contains(where: { $0.original.id == message.id }),
                  quotes.count < 6 else { return }
            let text = excerpt ?? message.text
            guard text.utf8.count <= space else { return }
            space -= text.utf8.count
            quotes.append(Quote(original: message, text: text, score: 8, position: position))
        }
        for original in history.relatedOriginals(question, at: substantive, anchors: anchors,
                                                 amendment: Self.amendment, selectedField:field?.id) {
            keep(original)
        }
        guard field == nil else { return }
        // A short preface can precede a replacement. Only join two
        // independently matched declarations with ordinary acknowledgments.
        // Keep the full utterance, not a value inferred from its last clause.
        if let i = anchors.min(), anchors.contains(i + 2),
           history.keyed?.framesEdit(window[i][0].id, window[i + 2][0].id) == true {
            let group = window[i...i + 2]
            let middle = window[i + 1][0]
            if group.allSatisfy({ history.localPairs[$0[0].id]?.reportSource != nil &&
                !recent.contains($0[0].id) && ServerState.isAcknowledgement($0[1].text) }),
               Self.adjacentResponse(window[i][1], reply: middle),
               Self.adjacentResponse(window[i + 1][1], reply: window[i + 2][0]),
               RecallPolicy.direct(middle.text) == middle.text, !HistoryQuery(middle.text).hasIdentifier,
               !Self.matches(middle.text, #"如果|假设|\b(?:if|unless|when)\b"#),
               let clause = middle.text.wholeMatch(of: /\p{L}{1,6}[，,]\s*([^，,;；\n]+)/),
               Self.amendment(String(clause.1)) {
                retain(group.map { ($0[0], nil) }, in: history, recent: recent)
                return
            }
        }
        // A short repeated reply to unrelated statements with no
        // numbers or matching terms contributes no distinct evidence.
        // Keep answers to questions and menus used by a subsequent choice.
        func repeatedConfirmation(_ i: Int) -> Bool {
            let text = window[i][1].text
            guard text.utf8.count <= 24, !text.contains(where: { $0.isNumber }),
                  text.split(whereSeparator:{ $0.isWhitespace || $0.isPunctuation }).count == 1,
                  !window[i][0].text.contains(where: { "?？".contains($0) }), match.score(text) == 0,
                  i + 1 == window.endIndex || !Self.hasChoice(window[i+1][0].text) else { return false }
            return candidates.contains { $0 != i && window[$0][1].text == text }
        }
        for i in anchors {
            let user = window[i][0], answer = window[i][1]
            guard answer.text.utf8.count <= 768, answer.text != user.text else { continue }
            keep(user)
            let acknowledgement = ServerState.isAcknowledgement(answer.text) || repeatedConfirmation(i)
            if !acknowledgement { keep(answer, position: "task/pair") }
            // Stop at the first substantive reply in this bounded suffix.
            // Repeated headings already classified above cannot mask it.
            // Unlike a direct response to a proposal, a separated statement
            // must have an object in common with the original user text.
            if let j = ((i + 1)..<window.endIndex).first(where: { !noise.contains($0) }) {
                let next = window[j][0]
                guard history.order[answer.id].map({ $0 + 2 * (j - i) - 1 }) == history.order[next.id],
                      Self.adjacentResponse(answer, reply: next) else { continue }
                // A weak lexical neighbour cannot extend a translated
                // match across intervening turns under a different label.
                if related.contains(user.id), !related.contains(next.id), j > i + 1, acknowledgement,
                   substantive.count >= 3, repeatedConfirmation(j), history.localPairs[next.id]?.derived == false { continue }
                var words = [String]()
                let shared = HistoryQuery(user.text).score(next.text,matches:&words)
                // A single incidental word (for example a location in
                // two unrelated events) cannot establish a shared topic.
                let incidental = words.count == 1 && shared < 512 && words[0].allSatisfy(\.isASCII) &&
                    match.score(words[0]) == 0 && match.score(next.text) == 0
                if (j == i + 1 && (!acknowledgement || Self.amendment(next.text))) || paired(i, j) ||
                    (shared >= 2 && !incidental) || HistoryQuery.repeatsSubject(user.text, in: next.text) {
                    keep(next)
                    if j == i + 1, !lookBack, candidates.contains(j+1),
                       quotes.contains(where: { $0.original.id == next.id }) || ranked.contains(next.id),
                       let withdrawal = history.withdrawal(afterAdoptionAt: j) {
                        keep(withdrawal)
                    }
                    // A reply to a question may be split over two turns.
                    // Reuse the same checked three-turn link as older hits,
                    // only when the first part was actually retained.
                    if j == i + 1, j + 1 < window.endIndex, answer.text.contains(where: { "?？".contains($0) }),
                       ranked.contains(next.id) || quotes.contains(where: { $0.original.id == next.id }) {
                        let tail = window[j + 1]
                        if Self.linkedThread(match, in: history, recent: recent, selected: [user.id], earlier: true)?.count == 3 {
                            keep(tail[0])
                        } else if anchors.last == j + 1, !lookBack, !match.hasIdentifier,
                                  !related.contains(tail[0].id), match.score(user.text) >= 6,
                                  match.score(tail[0].text) == 2, match.score(tail[1].text) == 0 {
                            // An unlinked third turn cannot become a second
                            // topic and bring its reply on one weak overlap.
                            suppressed.insert(tail[0].id)
                            anchors.removeLast()
                            break
                        }
                    }
                }
            }
        }
        // A later user message may have depended directly on this exchange
        // even if the new query paraphrases it. Verify BOTH that stored edge
        // and overlap of the two originals. Never expand a derived answer.
        let subjects = anchors.map { (window[$0][1].id, HistoryQuery(window[$0][0].text)) }
        var selected = [(message: Message, score: Int)]()
        for i in candidates where !noise.contains(i) {
            let user = window[i][0]
            guard !recent.contains(user.id), let parents = history.localPairs[user.id]?.parents else { continue }
            let score = match.score(user.text)
            let linked = user.text.utf8.count <= 512 && subjects.contains { id, subject in
                guard parents[id] != nil else { return false }
                let shared = subject.score(user.text)
                return shared >= 4 || (shared > 0 && parents.count == 1)
            }
            if score > 5 || linked { selected.append((user, score + (linked ? 8 : 0))) }
        }
        for (user, _) in selected.sorted(by: { $0.score > $1.score }).prefix(subjects.isEmpty ? 1 : 3) {
            let hit = HistoryExcerpt(user, version: history.version(of: user), query: match)
            keep(user, position: "task/" + hit.location.position, excerpt: hit.text)
        }
    }
}
