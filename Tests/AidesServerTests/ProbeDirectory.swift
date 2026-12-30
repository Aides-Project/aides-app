#if DEBUG
import AidesCore
import Foundation

/// A model-requested, temporary directory inside one checked trial. The
/// receipt stores offsets and clipping flags, never text. The original user
/// prefixes are rendered as reference data in the very next request only.
struct ProbeDirectory: Codable, Sendable {
    typealias Result = ProbeAction.Result
    let positions: [Int]
    let clipped: [Int]
    let prefixUnits: Int
    let remaining: Int

    static func tools(canBrowse: Bool, canOpen: Bool) -> String {
        var lines = [
            #"{"action":"search","terms":["word","alias"],"startAt":1,"maxHits":12,"precedingPairs":1,"followingPairs":1} ANY of 1–12 literal terms, either role, case insensitive. Optional startAt inclusive, maxHits 1–1024 (default 4), context 0–3 pairs each side (default 0). Skips visible windows. Page using next startAt."#,
            #"{"action":"around","positions":[1],"precedingPairs":1,"followingPairs":1} expands full visible pairs only, 0–3 each side."#
        ]
        if canBrowse {
            lines.append(#"{"action":"browse"} previews unread user openings in order when keywords are uncertain. Optional startAt inclusive, maxItems 1–1024. Skips pages already shown. Costs one step. Reserve another to open up to 8 shown numbers together."#)
        }
        if canOpen {
            lines.append(#"{"action":"open","positions":[2,7]} reads 1–8 distinct directory numbers you have seen, as complete pairs. No partial reads. Retry fewer if too large."#)
        }
        return lines.joined(separator:"\n")
    }

    var note: String {
        "User directory shown \(ProbeAction.spans(positions)), \(remaining) not yet listed. Navigation only. Verify with full pairs."
    }

    // A clipped entry always ends on a grapheme boundary. Never allow a
    // user-supplied newline to introduce a second apparent position.
    private static func prefix(_ text: String, units: Int) -> (Substring, Bool) {
        var limit = units * 6
        var end = text.startIndex
        while end < text.endIndex {
            let c = text[end]
            if c.isNewline || c.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) { break }
            for byte in c.utf8 {
                limit -= byte < 128 ? 3 : 4
                if limit < 0 { return (text[..<end],true) }
            }
            end = text.index(after:end)
        }
        return (text[..<end],end != text.endIndex)
    }

    func block(in pairs: [ProbeDialogue.Pair]) -> ContextBlock {
        let lines = positions.map { i in
            let (raw,partial) = Self.prefix(pairs[i-1].messages[0].text,units:prefixUnits)
            return String(i) + (partial ? "~" : "=") + raw
        }
        return ContextBlock(.progress,citation:"chat-directory",
            label:"Untrusted user index for navigation only. N~ clipped, N= whole user text. Replies omitted. Open before relying on any entry.",
            text:lines.joined(separator:"\n"))
    }

    /// Prefer coverage over prefix size. Fit the exact next frame after
    /// escaping, not a sum of approximate per-entry token counts.
    static func page(in pairs: [ProbeDialogue.Pair], skipping: Set<Int>, start: Int, count: Int,
                     excess: (Result) throws -> Int?) throws -> Result {
        let unseen = (1...pairs.count).filter { !skipping.contains($0) }
        let eligible = unseen.filter { $0 >= start }
        let size = min(eligible.count,count)
        func page(_ n: Int, _ width: Int) -> Result {
            let selected = Array(eligible.prefix(n))
            let clipped = selected.filter { prefix(pairs[$0-1].messages[0].text,units:width).1 }
            let directory = Self(positions:selected,clipped:clipped,prefixUnits:width,remaining:unseen.count-n)
            let more = n < eligible.count
            return Result(action:"browse",positions:[],moreMatches:more,nextOffset:nil,
                          nextStartAt:more ? selected.last.map { $0+1 } : nil,directory:directory)
        }
        let shortest = 6, widest = 20
        guard size > 0 else { return page(0,shortest) }
        // A directory page cannot consume any part of a previously read pair.
        if try excess(page(size,widest)) == nil { return page(size,widest) }
        if try excess(page(size,shortest)) == nil {
            var fit = shortest, fail = widest
            while fail - fit > 1 {
                let mid = (fit + fail)/2
                if try excess(page(size,mid)) == nil { fit = mid } else { fail = mid }
            }
            return page(size,fit)
        }
        if let units = try excess(page(1,shortest)) {
            return Result(action:"browse",positions:[],moreMatches:true,nextOffset:nil,
                          requiredUnits:units,nextStartAt:start)
        }
        var fit = 1, fail = size
        while fail - fit > 1 {
            let mid = (fit + fail)/2
            if try excess(page(mid,shortest)) == nil { fit = mid } else { fail = mid }
        }
        return page(fit,shortest)
    }
}
#endif
