import AidesCore
import Foundation

/// The absence of a decoded record selector is not evidence that a page
/// was requested. Resolve an entire population against the selected storage
/// inventory. An unknown clause cannot supply a second source or a filter.
struct CloudListPopulation {
    let lists: [ComponentContextRead]
    private(set) var titlesOnly = false

    private func addresses(_ names: String) -> Set<SourceLocation>? {
        let label = names.trimmingCharacters(in: .whitespaces)
        let single = lists.filter { $0.hasListName(label) || $0.localListNoun == label }
        if !single.isEmpty { return single.count == 1 ? [single[0].location] : nil }
        if label == "both lists" || label == "both tables" {
            return lists.count == 2 ? Set(lists.map(\.location)) : nil
        }
        let parts = label.replacing(/^both[ ]/, with: "").split(separator: " ")
        guard let split = parts.firstIndex(of:"and"), parts.lastIndex(of:"and") == split else { return nil }
        let a = parts[..<split].joined(separator:" ")
        let b = parts[(split + 1)...].joined(separator:" ")
        let left = lists.filter { $0.hasListName(a) }
        let right = lists.filter { $0.hasListName(b) }
        guard !a.isEmpty, !b.isEmpty, left.count == 1, right.count == 1,
              left[0].location != right[0].location else { return nil }
        return [left[0].location, right[0].location]
    }

    /// A whole-list request or bounded prefix is independent of its output
    /// projection. A count, area name or comparison alone cannot select rows.
    mutating func resolve(_ text: String) -> Set<SourceLocation> {
        titlesOnly = false
        guard text.utf8.count <= 1024, text == RecallPolicy.direct(text) else { return [] }
        let clauses = text.lowercased().split { "，,。.!！？?;；\n".contains($0) }
        // Universal column projection over the explicitly supplied lists.
        // Never take "the title", a missing value, or a follow-up clause
        // as referring to all rows. Require the same field on every source.
        if clauses.count == 1, let part = clauses.first,
           part.trimmingCharacters(in: .whitespaces).wholeMatch(of: /(?:please )?(?:list|show me|give me) (?:only )?(?:all titles|every title|each title)(?: once)?/) != nil,
           lists.allSatisfy({ $0.listStringFields.contains("title") && CloudListView.asksForTitles(text, from: $0) }) {
            titlesOnly = true
            return Set(lists.map(\.location))
        }
        var selected: Set<SourceLocation>?
        var area: String?
        var population = false
        for (index, clause) in clauses.enumerated() {
            let body = clause.trimmingCharacters(in: .whitespaces)
            if index == 0, let location = body.wholeMatch(of: /in (.+)/) {
                area = String(location.1)
                continue
            }
            if index == 0, let location = body.wholeMatch(of: /在\s*(?:(.+?)\s*的\s*)?(.+?)\s*[里中]/) {
                area = location.1.map { $0.trimmingCharacters(in:.whitespaces) }
                guard let sources = addresses(String(location.2)) else { return [] }
                selected = sources
                continue
            }
            if population {
                if body.wholeMatch(of: /(?:read |show me |list )?(?:at most |up to )?(?:[0-9]+|one|two|three|four|five|six|seven|eight|nine|ten) (?:rows|entries|items|records)(?: in total| per page)?|(?:listing|show|give me) (?:each|every) title once|(?:请)?(?:告诉我|列出|显示)(?:它们的)?标题/) != nil {
                    if body.contains(/\btitles?\b|标题/) { titlesOnly = true }
                    continue
                }
                if selected?.count == 2,
                   body.wholeMatch(of: /compare (?:their|the) (?:records|entries|titles)|(?:find|list) (?:the )?(?:shared|common) titles(?: and (?:flag|show) differences)?(?: with evidence)?/) != nil {
                    continue
                }
            }
            let command = body.replacing(/^(?:please |can you |could you )/, with:"")
            let request = command.replacing(/[ ]and (?:show|give) me (?:every|each) title(?: once)?$/, with:"")
            if request.wholeMatch(of: /(?:只|仅)?(?:看|查|读取?)前[零一二两三四五六七八九十百0-9]+(?:条|行)(?:记录)?/) != nil {
                population = true
                continue
            }
            guard let action = request.wholeMatch(of: /(?:just )?(?:check|open|show|list|read|compare|inspect|fetch|get)(?: me)? (?:only )?(.+)/) else { return [] }
            let object = String(action.1)
            let group = object.wholeMatch(of: /(?:the )?(?:(?:all|both|every|each|first|at most|up to) )?(?:(?:[0-9]+|one|two|three|four|five|six|seven|eight|nine|ten) )?(?:pages|rows|records|items|entries|titles)(?: in total| per page)?(?: (?:in|from|of) (.+))?/)
            if group != nil && object.contains(/\btitles\b/) || request != command {
                titlesOnly = true
            }
            let address = group == nil ? object : group?.1.map(String.init)
            if let address {
                guard let sources = addresses(address), selected == nil || selected == sources else { return [] }
                selected = sources
            }
            population = true
        }
        guard population, let result = selected ?? (lists.count == 1 ? [lists[0].location] : nil) else { return [] }
        if let area {
            guard lists.filter({ result.contains($0.location) }).allSatisfy({ $0.localAreaName?.lowercased() == area })
            else { return [] }
        }
        return result
    }
}
