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

    /// A suspected paged title comparison with an unknown operand must
    /// never turn into a generic row read. A quoted example cannot supply
    /// a missing address, page instruction or field.
    static func resolve(_ raw: String, lists: [ComponentContextRead]) -> Resolution {
        guard !lists.isEmpty else { return .unrelated }
        let direct = RecallPolicy.direct(raw)
        let text = direct.lowercased()
        guard text.contains(/\btitles?\b|标题/),
              text.contains(/\b(?:pages?|paging|at a time)\b|每页|每次|分页/) else { return .unrelated }
        guard raw.utf8.count <= 1024, raw == direct, let request = Request(text) else {
            let paired = text.contains(/\b(?:unique|common|shared|intersection|overlap|differences?|both lists|each list)\b|独有|特有|共同|共有|交集|差集|都有|各自|两(?:个列表|张表|表)/)
            return paired ? .unresolved : .unrelated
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

    private struct Request {
        let names: [String]
        let width: Int

        init?(_ text: String) {
            // Consume whole clauses, in any order. Assistant ordinals are
            // recognized only in the assignment, never as page counts.
            var sources: [String]?
            var count: Int?
            var throughEnd = false
            for part in text.split(whereSeparator: { ".,!?;，。！？；\n".contains($0) }) {
                let clause = part.trimmingCharacters(in: .whitespaces)
                // “列出共同标题和各自独有的标题” describes the output.
                // Its two groups are not connector names.
                if clause.wholeMatch(of: /(?:一直)?(?:翻|读|查|列)(?:到|至)(?:末页|最后一页)|(?:through|until) the last page/) != nil {
                    // An end marker only refines an already complete pair
                    // and width. It cannot supply either missing operand.
                    guard !throughEnd else { return nil }
                    throughEnd = true
                    continue
                }
                if Self.output(clause) { continue }
                if let names = Self.pair(clause) {
                    guard sources == nil else { return nil }
                    sources = names
                } else if let token = Self.pageSize(clause) {
                    guard count == nil, let n = Int(token) ?? ReadConditions.smallCounts[token],
                          (1...500).contains(n) else { return nil }
                    count = n
                } else { return nil }
            }
            guard let sources, let count else { return nil }
            names = sources
            width = count
        }

        private static func pair(_ clause: String) -> [String]? {
            if let pair = clause.wholeMatch(of:
                /(?:please )?(?:have|let|ask) (?:one|an?|the first) (?:assistant|sub-?agent) (?:to )?(?:read|check) ([a-z0-9_-]{1,48}) and (?:a second|another|the second)(?: (?:assistant|sub-?agent))? (?:to )?(?:read|check) ([a-z0-9_-]{1,48})/) {
                return [String(pair.1), String(pair.2)]
            }
            if let pair = clause.wholeMatch(of:
                /(?:please )?(?:read|check|compare|list|show|report|find|return) (?:(?:only )?(?:(?:the|all) )?titles (?:in|from|of|across) )?([a-z0-9_-]{1,48}) (?:and|&) ([a-z0-9_-]{1,48})(?: separately)?/) {
                return [String(pair.1), String(pair.2)]
            }
            if let pair = clause.wholeMatch(of:
                /(?:请|让|请让)?(?:(?:两|二|2)(?:位|名|个)?(?:助手|子任务|子代理))?(?:分别|分头|各自|并行|独立)?(?:列出|对比|比较|找出|查[看询找]?|读取?|核对|检查)\s*([\p{L}\p{N}_-]{1,48}?)\s*[和与及、]\s*([\p{L}\p{N}_-]{1,48}?)\s*的(?:全部|所有)?标题/) {
                return [String(pair.1), String(pair.2)]
            }
            return nil
        }

        private static func pageSize(_ clause: String) -> String? {
            if let page = clause.wholeMatch(of:
                /(?:for each (?:list|table) )?(?:(?:use|read|check) )?pages of ([a-z0-9-]{1,20})(?: (?:rows|entries|records))?/) {
                return String(page.1)
            }
            if let page = clause.wholeMatch(of:
                /(?:for each (?:list|table) )?(?:(?:page through|read|check|use) )?(?:(?:each|both) (?:lists?|tables?) )?([a-z0-9-]{1,20}) (?:rows?|entries|records?) (?:per page|at a time)/) {
                return String(page.1)
            }
            if let page = clause.wholeMatch(of:
                /(?:每(?:个列表|张表|份清单|表))?每(?:页|次)\s*(?:读[取]?|查[看]?|取)?\s*([一二两三四五六七八九十百0-9]{1,10})\s*[条行](?:记录)?/) {
                return String(page.1)
            }
            return nil
        }

        private static func output(_ clause: String) -> Bool {
            if clause.wholeMatch(of:
                /(?:do not (?:include|show|return)|no) (?:any )?other (?:columns|fields)|(?:不用|不必|不要|无需|别)(?:给我|显示|提供|返回|列出|包含)?(?:正文|其他字段|其他列)/) != nil { return true }
            // Only presentation terms. No actions, extra fields, row
            // predicates, quantities, negated reads, or source labels.
            if clause.wholeMatch(of:
                /(?:请|另|再|列出|指出|哪些|显示|给我|只要|仅|只|全部|所有|两表|两张表|两个列表|都有|共同|共有|交集|差集|重复|分别|各自|特有|独有|标题|和|与|及|的|并|、|\s)+/) != nil { return true }
            let words: Set<Substring> = [
                "and", "which", "what", "are", "is", "in", "on", "to", "of", "the", "each", "both", "lists",
                "tables", "list", "titles", "title", "all", "only", "show", "me", "report", "identify", "find",
                "give", "return", "compare", "group", "grouped", "into", "by", "common", "shared", "unique",
                "intersection", "overlap", "differences", "separately", "appear", "appears", "then"
            ]
            return !clause.isEmpty && clause.split(whereSeparator: \.isWhitespace).allSatisfy { words.contains($0) }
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
