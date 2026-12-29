import AidesCore
import Foundation

/// The assistant count, the per-list page width and the output column have
/// different roles. Resolve them once against the two selected operations.
/// This description can only narrow the ordinary read and dispatch grants.
enum ListTitleComparison {
    struct Bound: Sendable {
        let revisions: [SourceLocation: Int]
        let width: Int

        func contains(_ op: ComponentContextRead) -> Bool {
            guard let revision = revisions[op.location] else { return false }
            return op.revision == revision && op.listStringFields.contains("title")
        }
    }

    enum Resolution {
        case unrelated, unresolved, bound(Bound)
    }

    static func requested(_ raw: String, lists: [ComponentContextRead]) -> Bool {
        switch resolve(raw, lists: lists) {
        case .bound: return true
        case .unresolved: return false
        case .unrelated: break
        }
        let names = lists.filter { $0.listStringFields.contains("title") }.flatMap {
            [$0.component, $0.connectorName, $0.localListNoun].compactMap { $0 }
        }
        return matches(raw, names: names)
    }

    static func stride(_ raw: String, lists: [ComponentContextRead]) -> Int? {
        guard case let .bound(pair) = resolve(raw, lists: lists) else { return nil }
        return pair.width
    }

    private static func paged(_ text: String) -> Bool {
        text.contains(/\b(?:pages?|paging|at a time|batches of)\b|每页|每次|每批|分页|末页|最后一页/)
    }

    /// A negative control can only withhold the delegation option. Do not
    /// count wording in an example or the mere absence of a team request.
    static func declinesDelegation(_ raw: String) -> Bool {
        let text = RecallPolicy.direct(raw).lowercased()
        guard paged(text), text.contains(/\btitles?\b|标题/) else { return false }
        if text.contains(/\b(?:yourself|alone|solo|on your own)\b|自己|独自|单独/) { return true }
        return text.split(whereSeparator: { ".,!?;，。！？；\n".contains($0) }).contains {
            Request.solo($0.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
    }

    /// A restriction can require a narrower view even if we cannot bind
    /// its projection. This signal may block a raw result, never grant one.
    static func restrictsOutput(_ direct: String) -> Bool {
        let text = direct.lowercased()
        guard text.contains(/\btitles?\b|标题/) else { return false }
        let page = paged(text)
        let comparison = text.contains(/\b(?:compare|both lists|each list|shared|unique|intersection|overlap|differences?)\b|比较|对比|两表|各自|共同|共有|独有|交集|差集/)
        let exclusion = text.contains(/\b(?:exclude|omit|without|nothing else|other (?:fields?|columns?)|do not (?:show|include|send|return))\b|排除|不要|无需|不用|不含|其他(?:字段|列)/)
        let only = text.contains(/\btitles?[- ]only\b|\b(?:only|just|solely)\b[^.!?;\n]{0,80}\btitles?\b|[仅只][^。！？；\n]{0,48}标题(?!为|是|叫|[:：])/)
        // Comparing whole records can include title differences as one
        // finding. A narrower instruction always takes precedence.
        let whole = text.contains(/\bcompare (?:their |the |both |all )?(?:full |complete )?(?:records|rows)\b|(?:对比|比较)(?:两表的)?(?:完整|全部)记录/)
        return page || (comparison && !whole) || exclusion || only
    }

    /// A suspected paged title comparison with an unknown operand must
    /// never turn into a generic row read. A quoted example cannot supply
    /// a missing address, page instruction or field.
    static func resolve(_ raw: String, lists: [ComponentContextRead]) -> Resolution {
        guard !lists.isEmpty else { return .unrelated }
        let direct = RecallPolicy.direct(raw)
        let text = direct.lowercased()
        guard text.contains(/\btitles?\b|标题/), paged(text) else { return .unrelated }
        guard raw.utf8.count <= 1024, raw == direct, let request = Request(text) else {
            let paired = text.contains(/\b(?:unique|common|shared|intersection|overlap|differences?|both lists|each list)\b|独有|特有|共同|共有|交集|差集|都有|各自|两(?:个列表|张表|表)/)
            // A request can name both lists without a comparison word.
            // Do not drop its page size or silently read extra columns.
            let multiple = lists.filter(\.explicit).count > 1 &&
                !lists.contains(where: { CloudListView.asksForTitles(raw, from: $0) })
            return paired || multiple ? .unresolved : .unrelated
        }
        guard lists.count == 2 else { return .unresolved }
        var revisions = [SourceLocation: Int]()
        for name in request.names {
            // A shared alias cannot be resolved by the other table's name.
            let matches = lists.filter { $0.hasListName(name) || $0.localListNoun == name }
            guard matches.count == 1, let op = matches.first, op.explicit, !op.privateTurn,
                  ReadConditions.pagedList(op), op.effects == "read", !op.mutatingAction,
                  op.listStringFields.contains("title"), let revision = op.revision,
                  revisions.updateValue(revision, forKey: op.location) == nil else { return .unresolved }
        }
        return .bound(Bound(revisions: revisions, width: request.width))
    }

    /// A complete clause may combine a staffing instruction, a source
    /// pair, a page width and a terminal condition. Consume only complete
    /// phrases. No free-form suffix can supply a new field, filter or cap.
    private struct Request {
        let names: [String]
        let width: Int

        static func solo(_ clause: String) -> Bool {
            TitleReadIntent.declinesHelpers(clause) || clause.wholeMatch(of:
                /(?:please )?(?:do (?:it|this) |work |answer )?(?:yourself|alone|solo|on your own)|(?:please )?(?:without|do not use|don't use|no) (?:any )?(?:helpers?|assistants?|(?:sub-?)?agents?)|请?你?(?:独自|自己|单独|独立)(?:处理|完成|回答)/) != nil
        }

        init?(_ text: String) {
            guard text.utf8.count <= 1024 else { return nil }
            var sources = [String]()
            var count: Int?
            var throughEnd = false
            var team = false
            var outputs = [String]()
            for part in text.split(whereSeparator: { ".,!?;，。！？；\n".contains($0) }) {
                var clause = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if clause.isEmpty || Self.solo(clause) { continue }

                // A role count is never a page size. Split assignments must
                // still name two different live lists, in the given order.
                if clause.wholeMatch(of: /(?:please )?(?:ask|use|have) (?:one|a|an) (?:assistant|helper|sub-?agent) per (?:list|table)/) != nil {
                    team = true
                    continue
                }
                if let role = clause.prefixMatch(of:
                    /(?:please )?(?:use|ask|have|let) (?:two|2) (?:helpers|assistants|(?:sub-?)?agents)\b(?: to\b)?|请?(?:让|使用|用|请|安排|派)?(?:两|二|2)(?:位|名|个)?(?:子?助手|子任务|子代理)/) {
                    team = true
                    clause.removeSubrange(role.range)
                } else if let owner = clause.prefixMatch(of: /请?你?(?:自己|独自|单独)|(?:please )?(?:on your own|by yourself)\b/) {
                    clause.removeSubrange(owner.range)
                }
                clause = clause.trimmingCharacters(in: .whitespaces)
                if clause.isEmpty || (team && clause == "one per list") { continue }

                // Recognize the end of a list, never a page number or a
                // conditional stop. A left-over condition fails below.
                var page = false
                if let prefix = clause.prefixMatch(of: /(?:分别|分头|各自)?从头到尾(?=读取?|查|看|核对|检查)/) {
                    guard !throughEnd else { return nil }
                    throughEnd = true
                    clause.removeSubrange(prefix.range)
                }
                if let end = clause.firstMatch(of:
                    /(?:\b(?:until|through|to) (?:you reach )?(?:the )?(?:very )?(?:last page|final page|end(?: of (?:each|both) lists?)?|(?:both lists|they) are exhausted|each list is exhausted|(?:there are )?no more (?:pages|rows|records))|(?:一直|直|直到|直至)?(?:读取?|查|看|翻|列|逐页读)?(?:到|至)(?:最后一页|最后|末页|结尾|末尾|没有下一页|没有更多(?:数据|记录)?|(?:两张表|两个列表|两边)都(?:读|查|翻)完)(?:为止)?)$/) {
                    guard !throughEnd else { return nil }
                    throughEnd = true
                    page = true
                    clause.removeSubrange(end.range)
                }
                if let size = clause.firstMatch(of:
                    /\b(?:pages of|page size(?: of)?|batches of) ([a-z0-9-]{1,20})(?: (?:rows?|items?|entries|records?))?\b|\b([a-z0-9-]{1,20})(?: (?:rows?|items?|entries|records?))? (?:per page|at a time)\b|每(?:次|页|批)\s*(?:各)?(?:只(?:能)?|仅限?)?(?:读取?|查[看]?|取)?\s*([零一二两三四五六七八九十百0-9]{1,10})\s*[条行](?:记录)?/) {
                    guard count == nil, let token = size.1 ?? size.2 ?? size.3,
                          let n = Int(token) ?? ReadConditions.smallCounts[String(token)], (1...500).contains(n)
                    else { return nil }
                    count = n
                    page = true
                    let before = clause[..<size.range.lowerBound].trimmingCharacters(in: .whitespaces)
                    let after = clause[size.range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if Self.pageFrame(before) { clause = after }
                    else if after.isEmpty {
                        clause = before.replacing(/\s(?:in|with|using|at)$|按$/, with: "")
                    } else { return nil }
                }
                clause = clause.trimmingCharacters(in: .whitespaces)
                if page && Self.pageFrame(clause) { continue }
                if Self.output(clause) { continue }
                if let owner = clause.firstMatch(of: /\s(?:yourself|on your own|by yourself|alone|solo)$/) {
                    clause.removeSubrange(owner.range)
                }
                if let hand = clause.wholeMatch(of:
                    /(?:请|让|请让)?(?:另|第)?[一二](?:位|名|个)(?:子?助手|子任务|子代理)?(?:负责)?(?:查[看询]?|读取?|核对|检查)\s*([\p{L}\p{N}_-]{1,48})/) {
                    team = true
                    sources.append(String(hand.1))
                } else if let hand = clause.wholeMatch(of:
                    /(?:(?:have|ask|let|and) )?(?:one|the first|the second|the other|another|a second) (?:helper |assistant |(?:sub-?)?agent )?(?:(?:to )?(?:check|read)|for) ([a-z0-9_-]{1,48})/) {
                    team = true
                    sources.append(String(hand.1))
                } else if let pair = Self.pair(clause) {
                    if clause.contains(/\b(?:helper|assistant|(?:sub-?)?agent|one for)\b/) { team = true }
                    sources += pair
                } else { outputs.append(clause) }
            }
            guard let count, sources.count == 2, !(team && ListTitleComparison.declinesDelegation(text))
            else { return nil }
            // A label in a presentation clause is not a source selector.
            // An isolated “only Tasks” must never silently disappear.
            if !outputs.isEmpty {
                guard sources.allSatisfy({ name in outputs.contains { $0.contains(name) } }),
                      outputs.allSatisfy({ $0.contains(/\b(?:unique|only in)\b|独有|特有|只在/) &&
                          Self.output($0, names: sources) }) else { return nil }
            }
            names = sources
            width = count
        }

        /// A width or a terminal may also stand alone. Do not discard an
        /// arbitrary noun or action next to a recognized number.
        private static func pageFrame(_ text: String) -> Bool {
            if text.isEmpty { return true }
            return text.wholeMatch(of:
                /(?:for (?:each|both) (?:lists?|tables?) )?(?:(?:page through|read|check|use|continue reading|continue paging|keep reading|keep going|continue|go|work)(?: (?:each|both) (?:lists?|tables?))?|(?:each|both) (?:lists?|tables?))(?: (?:in|with|using|at))?|请?(?:每(?:个列表|张表|份清单|表)|两表|两个列表|两张表|各自|分别)?(?:都|各)?(?:按|分页|逐页|读完|继续)?/) != nil
        }

        private static func pair(_ clause: String) -> [String]? {
            if let pair = clause.wholeMatch(of:
                /(?:please )?(?:(?:have|let|ask) )?(?:one|an?|the first) (?:(?:helper|assistant|(?:sub-?)?agent) )?(?:(?:to )?(?:read|check)|for) ([a-z0-9_-]{1,48}) and (?:one|a second|another|the other|the second)(?: (?:helper|assistant|(?:sub-?)?agent))? (?:(?:to )?(?:read|check)|for) ([a-z0-9_-]{1,48})/) {
                return [String(pair.1), String(pair.2)]
            }
            if let pair = clause.wholeMatch(of:
                /(?:please )?(?:(?:independently|separately) )?(?:read|check|compare|list|show|report|find|return|page through|go through) (?:(?:(?:only|all|the) ){0,2}titles (?:in|from|of|across|between) )?([a-z0-9_-]{1,48}) (?:and|with|&) ([a-z0-9_-]{1,48})(?: (?:separately|independently|in parallel|page by page))?/) {
                return [String(pair.1), String(pair.2)]
            }
            if let pair = clause.wholeMatch(of:
                /请?(?:分别|分头|各自|并行|独立)?(?:分页|逐页)?(?:列出|对比|比较|找出|查[看询找完]?|读(?:[取完]|一遍)?|核对|检查|看完)\s*([\p{L}\p{N}_-]{1,48}?)\s*[和与及、]\s*([\p{L}\p{N}_-]{1,48}?)\s*(?:的(?:全部|所有)?标题)?/) {
                return [String(pair.1), String(pair.2)]
            }
            if let pair = clause.wholeMatch(of:
                /([\p{L}\p{N}_-]{1,48}?)\s*[和与及、]\s*([\p{L}\p{N}_-]{1,48}?)\s*(?:都|分别|各自)?(?:分页|逐页)?(?:读取?|读完|查完|核对|检查)/) {
                return [String(pair.1), String(pair.2)]
            }
            return nil
        }

        private static func output(_ clause: String, names: [String] = []) -> Bool {
            guard !["only", "just", "仅", "只"].contains(clause) else { return false }
            if TitleReadIntent.excludesOtherOutputs(clause,retaining:["title"]) { return true }
            if clause.wholeMatch(of:
                /(?:两(?:张清单|个列表|张表|表)(?:里|中)?)?各(?:自)?有(?:几|多少)个标题|(?:共同|共有|独有|相同)的?标题是(?:什么|哪些)|哪些是(?:共同|共有|独有|相同)的?标题/) != nil { return true }
            // A set operation on already returned titles cannot select
            // another column or change the read limit.
            if clause.wholeMatch(of: /(?:give me|show|list|return|report) (?:only )?titles (?:found|present|appearing) (?:on|in) (?:exactly|only) one list(?: and (?:label|identify) which one)?/) != nil {
                return true
            }
            if clause.wholeMatch(of:
                /(?:(?:do not|don't) (?:include|show|return)|no|exclude|omit) (?:any |all )?(?:other (?:columns|fields)|bodies|body text)|(?:不用|不必|不要|无需|不需要|别)(?:给我|显示|提供|返回|列出|包含)?(?:正文|(?:其他|别的)(?:字段|列))(?:[和或及、](?:其他字段|其他列))?/) != nil { return true }
            // Match a closed vocabulary rather than backtracking over all
            // possible subdivisions of a Chinese output instruction.
            var text = clause.replacing(/请|另外|另|再|列出|找出|指出|哪些|显示|给我|返回|输出|只要|只需|仅|只|全部|所有|两表|两张表|两个列表|两者|双方|两边|都有|共同|共有|共享|相同|交集|差集|重复|分别|各自|特有|独有|标题|出现在|出现|在|里|中|以及|和|与|及|的|并|、/, with: " ")
            for name in names where name.contains(/\p{Han}/) {
                text = text.replacingOccurrences(of: name, with: " ")
            }
            let words: Set<Substring> = [
                "and", "which", "what", "are", "is", "in", "on", "to", "of", "the", "each", "both", "lists",
                "tables", "list", "titles", "title", "all", "only", "show", "me", "report", "identify", "find",
                "give", "return", "compare", "group", "grouped", "into", "by", "common", "shared", "unique",
                "intersection", "overlap", "differences", "separately", "appear", "appears", "then",
                "present", "for", "ones", "those", "that", "they", "have", "just", "please", "display", "exclusive"
            ]
            return !clause.isEmpty && text.split(whereSeparator: \.isWhitespace).allSatisfy {
                words.contains($0) || names.contains(String($0))
            }
        }
    }

    static func matches(_ raw: String, names: [String]) -> Bool {
        guard raw.utf8.count <= 2048, RecallPolicy.direct(raw) == raw else { return false }
        var text = raw.lowercased()
        guard text.contains(/\btitles?\b|标题/),
              text.contains(/\b(?:list|show|give|which|compare|identify|find|return|display|report|only)\b|列出|哪些|比较|对比|给我|显示|找出|只要|只看|仅看/),
              text.contains(/\b(?:pages?|paging|both|across|each|common|shared|intersection|unique|overlap|compare|differences?)\b|每页|分页|两[个张份]|各自|共同|共有|独有|重复|交集|差集|比较|对比/)
        else { return false }
        let labels = Set(names.map { $0.lowercased() })
        if let request = Request(text) {
            return Set(request.names).count == 2 && Set(request.names).isSubset(of: labels)
        }
        for name in labels.sorted(by: { $0.count > $1.count }) {
            guard name.wholeMatch(of: /[\p{L}\d][\p{L}\d -]{0,48}/) != nil else { continue }
            let boundary = name.contains(/\p{Han}/) ? "" : #"\b"#
            text = text.replacingOccurrences(of: boundary + NSRegularExpression.escapedPattern(for: name) + boundary,
                                              with: " ", options: .regularExpression)
        }
        let vocabulary: Set<Substring> = [
            "please", "show", "give", "me", "list", "lists", "compare", "which", "what", "identify", "find",
            "return", "display", "report", "read", "check", "use", "using", "per", "page", "pages", "paging",
            "size", "rows", "entries", "records", "items", "titles", "title", "only", "all", "the", "a", "from",
            "in", "of", "for", "to", "between", "across", "each", "both", "and", "or", "is", "are", "appear",
            "appears", "unique", "common", "shared", "intersection", "overlap", "differences", "difference",
            "separately", "respectively", "selected", "one", "two", "three", "four", "five", "ten", "at", "time",
            "assistant", "assistants", "independently", "parallel", "with", "then", "once", "no", "other", "fields"
        ]
        text = text.replacing(/标题|哪些|分别|列出|指出|只要|只看|仅看|比较|对比|每页|分页|每次|每个|每张|列表|清单|助手|共同|共有|各自|独有|重复|都有|交集|差集|给我|显示|找出|并行|独立|选中|已选|然后|[请从在里中和与并及的只仅表有是个张条行份按各一二两三四五六七八九十]/, with: " ")
        return text.split { $0.isWhitespace || $0.isNumber || ".,!?;:，。！？；：、&".contains($0) }
            .allSatisfy { vocabulary.contains($0) }
    }
}
