import Foundation

/// User-directed output minimization, independent of whether the parent
/// delegates. Only stride() can additionally bind an explicit page width,
/// never select an operation or replace its authorization checks.
enum ListTitleComparison {
    /// A column projection and a width alone do not authorize enumerating
    /// every row. Check the objects of the initial list action independently.
    static func wholeLists(_ raw: String, lists: [ComponentContextRead]) -> Bool {
        let clauses = raw.lowercased().split { "，,。.!！？?;；\n".contains($0) }
        guard let head = clauses.first?.trimmingCharacters(in: .whitespaces),
              let pair = head.wholeMatch(of: /(?:please )?(?:list|show|compare) (?:the |all )?titles (?:in|of|from) ([a-z0-9_-]+) (?:and|&) ([a-z0-9_-]+)|(?:请)?(?:列出|比较|对比)(\p{Han}+?)[和与](\p{Han}+?)的标题/) else { return false }
        let labels = [pair.1 ?? pair.3, pair.2 ?? pair.4].compactMap { $0.map(String.init) }
        let owners = labels.compactMap { label -> ComponentContextRead? in
            let ops = lists.filter { $0.hasListName(label) || $0.localListNoun == label }
            return ops.count == 1 ? ops[0] : nil
        }
        guard Set(owners.map(\.location)).count == 2 else { return false }
        // The remaining clauses may specify page width and compare columns,
        // never request a different population or a particular record.
        return clauses.dropFirst().allSatisfy { clause in
            let text = clause.trimmingCharacters(in: .whitespaces)
            if text.wholeMatch(of: /(?:for each list )?(?:use )?(?:pages of [a-z0-9]+|[a-z0-9]+ (?:rows|records|entries) per page)|(?:每个列表)?每页[一二两三四五六七八九十0-9]+[条行]/) != nil { return true }
            return text.wholeMatch(of: /(?:and )?which (?:titles )?(?:are |appear )?(?:in both lists|unique to each|common to both)|哪些(?:标题)?(?:两个列表)?(?:都有|各自独有)|找出共同标题/) != nil
        }
    }

    static func requested(_ raw: String, lists: [ComponentContextRead]) -> Bool {
        let names = lists.filter { $0.listStringFields.contains("title") }.flatMap {
            [$0.component, $0.connectorName, $0.localListNoun].compactMap { $0 }
        }
        return matches(raw, names: names)
    }

    /// Bind one explicit page width to two individually named, already
    /// selected storage lists. A first-page instruction, a separate total,
    /// or a second number must never become a continuation.
    static func stride(_ raw: String, lists: [ComponentContextRead]) -> Int? {
        let text = raw.lowercased()
        guard lists.count == 2, Set(lists.map(\.location)).count == 2,
              lists.allSatisfy({ $0.explicit && $0.effects == "read" && !$0.mutatingAction &&
                  $0.listStringFields.contains("title") && $0.revision != nil }),
              requested(text, lists: lists),
              text.contains(/\b(?:unique|common|intersection|overlap|differences?)\b|独有|共同|共有|交集|差集|都有/),
              let names = text.firstMatch(of: /\b([\p{L}0-9_-]+)\s+(?:and|&)\s+([\p{L}0-9_-]+)\b|(?:列出|对比|比较|找出)([\p{L}0-9_-]+?)[和与、]([\p{L}0-9_-]+?)的标题/)
        else { return nil }
        let tokens = [names.1 ?? names.3, names.2 ?? names.4].compactMap { $0.map { String($0) } }
        let targets = tokens.compactMap { token -> ComponentContextRead? in
            let matching = lists.filter { $0.hasListName(token) || $0.localListNoun == token }
            return matching.count == 1 ? matching.first : nil
        }
        guard Set(targets.map(\.location)).count == 2 else { return nil }
        let sizes = text.matches(of: /\bpages of ([a-z0-9-]+)\b|\b([a-z0-9-]+) (?:rows|records|entries) per page\b|每页\s*([一二两三四五六七八九十0-9]+)\s*[行条]/)
        guard sizes.count == 1, let m = sizes.first, let token = m.1 ?? m.2 ?? m.3 else { return nil }
        var rest = text
        rest.removeSubrange(m.range)
        // Swift's Unicode digit class also matches 两. A reference to
        // both named lists is not a second quantity of records or pages.
        rest = rest.replacing(/两(?:个列表|张表|份清单)|\bboth lists\b/, with: " ")
        guard !rest.contains(/\d|\b(?:one|two|three|four|five|ten|first|at most|only the first)\b|[一三四五六七八九十前]|两[条行]/) else { return nil }
        return (Int(token) ?? ReadConditions.smallCounts[String(token)]).flatMap { (1...500).contains($0) ? $0 : nil }
    }

    static func matches(_ raw: String, names: [String]) -> Bool {
        guard raw.utf8.count <= 2048, RecallPolicy.direct(raw) == raw else { return false }
        var text = raw.lowercased()
        guard text.contains(/\btitles?\b|标题/),
              text.contains(/\b(?:list|show|give|which|compare|identify|find|return|display|report|only)\b|列出|哪些|比较|对比|给我|显示|找出|只要|只看|仅看/),
              text.contains(/\b(?:pages?|paging|both|across|each|common|shared|intersection|unique|overlap|compare|differences?)\b|每页|分页|两[个张份]|各自|共同|共有|独有|重复|交集|差集|比较|对比/)
        else { return false }
        for name in Set(names.map { $0.lowercased() }).sorted(by: { $0.count > $1.count }) {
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
