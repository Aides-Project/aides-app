#if DEBUG
import Foundation

/// One local literal scan inside a pre-approved, immutable slice. The model
/// chooses terms, page ceiling and context. No ranking, stemming or summaries.
struct ProbeKeywordPage {
    let terms: [String]
    let start, maxHits, preceding, following: Int

    typealias Result = ProbeAction.Result

    static let instructions = """
    {"action":"search","terms":["word","alias"],"startAt":1,"maxHits":12,"precedingPairs":1,"followingPairs":2} finds ANY of 1–12 literal terms in either role, ignoring case. Choose words and languages yourself. Optional startAt is the first hit position to consider (default 1). maxHits is a page ceiling of 1–1024 hits (default 4). Add 0–3 whole pairs on each side of each hit (default 0). Pages skip windows already visible and return as many whole windows as fit, in order. Continue with the suggested startAt, change terms or use a range. No new hits does not prove absence.
    {"action":"around","positions":[1,3],"precedingPairs":1,"followingPairs":2} expands one or more already visible positions by 0–3 pairs per side (specify both). Overlaps count once.
    """

    static func span(_ hit: Int, _ before: Int, _ after: Int, _ count: Int) -> ClosedRange<Int> {
        max(1,hit-before)...min(count,hit+after)
    }

    func run(pairs: [ProbeDialogue.Pair], visible: Set<Int>,
             excess: (Result) throws -> Int?) throws -> Result {
        var hits = [Int]()
        var covered = visible
        let n = pairs.count
        // The next unread window is only a continuation signal. Do not put
        // its hit position, text or the raw terms in a model instruction.
        for index in (start-1)..<n {
            let window = Self.span(index+1,preceding,following,n)
            guard !window.allSatisfy(covered.contains) else { continue }
            let matches = pairs[index].messages.contains { message in
                terms.contains { message.text.range(of:$0,options:[.literal,.caseInsensitive]) != nil }
            }
            if matches {
                hits.append(index+1)
                if hits.count > maxHits { break }
                covered.formUnion(window)
            }
        }

        func page(_ size: Int, full: Int? = nil) -> Result {
            let selected = Array(hits.prefix(size))
            let positions = Set(selected.flatMap { Self.span($0,preceding,following,n) })
            let more = hits.count > size
            return Result(action:"search",positions:positions.sorted(),moreMatches:more,nextOffset:nil,
                          nextStartAt:more ? selected.last.map { $0+1 } : nil,
                          hitPositions:selected,fullPageUnits:full)
        }

        // Only search is explicitly paged. read, range, around and all stay
        // atomic. Rebuild the exact next frame, including all prior evidence,
        // each time we test a smaller prefix. Never skip a costly first hit.
        let size = min(hits.count,maxHits)
        let requested = page(size)
        guard size > 0, let units = try excess(requested) else { return requested }
        let first = page(1,full:units)
        let firstCost: Int? = size == 1 ? units : try excess(first)
        if let needed = firstCost {
            return Result(action:"search",positions:[],moreMatches:true,nextOffset:nil,
                          requiredUnits:needed,nextStartAt:start,hitPositions:[],fullPageUnits:units)
        }
        var fit = 1, fail = size
        while fail - fit > 1 {
            let mid = (fit + fail)/2
            if try excess(page(mid,full:units)) == nil { fit = mid }
            else { fail = mid }
        }
        return page(fit,full:units)
    }
}
#endif
