import AidesCore
import AidesExecution
import Foundation

extension ChatReadAccess.Window {
    // Preserve the full-size previews for short windows and the earlier
    // protocol for callers without a single signed v13 interval.
    var usesCompactDirectory: Bool {
        pairs.count > 24 && !hasGaps && CurrentChatPositions.applies(request)
    }
}

/// Width measures the opening of each role in an index, never an original.
/// All rows come from the same checked read path as a regular preview.
enum ChatDirectory {
    static let minWidth = 4, maxWidth = 24
    static let instructions = """
    If visible evidence suffices, choose answer now. For missing decisions, totals or revisions, prefer a survey before keywords. Browse both speakers from 1, then open relevant pairs together when cheaper than reading all. Use all when needed for coverage, if it fits.
    Choose one JSON object. {"action":"answer"} stops lookup. Numbers count eligible pairs from 1, oldest first.
    {"action":"browse"} previews unread openings for navigation only. Optional startAt, maxItems 1–1024 (default up to the remaining scope). Each page replaces the previous previews. Smaller pages allow longer openings. Save a call to open originals.
    {"action":"open","positions":[2,5]} opens 1–64 distinct previously listed or opened numbers together. {"action":"around","positions":[2],"precedingPairs":1,"followingPairs":1} expands 1–8 listed or opened numbers.
    {"action":"range","start":1,"end":3} reads a continuous span inclusive. {"action":"all"} reads all eligible pairs if they fit.
    {"action":"search","terms":["word","别名"]} finds any of 1–12 literal terms (up to 96 bytes each), ignoring case, in either role. Optional startAt, maxHits 1–64 (default 4), precedingPairs and followingPairs (default 0).
    startAt is inclusive, default 1. Use the host's continuation position for another page. Neighbors stop at gaps, up to 3 each side.
    """

    // A visible separator, fake position or bidirectional control inside a
    // speaker's text must never create a row or move text to the other side.
    private static func opening(_ text: String, units: Int) -> String {
        var credit = units * 6
        var end = text.startIndex
        while end < text.endIndex {
            let c = text[end]
            if c.isNewline || c.unicodeScalars.contains(where: {
                $0.properties.isBidiControl || $0.value < 32 || (127...159).contains($0.value) ||
                    $0.value == 124 || $0.value == 126
            }) { break }
            for b in c.utf8 {
                switch b {
                case 34, 92: credit -= 6
                case 60, 62, 91, 93: credit -= 18
                case 0...127: credit -= 3
                default: credit -= 4
                }
            }
            if credit < 0 { break }
            end = text.index(after: end)
        }
        return String(text[..<end]) + (end < text.endIndex ? "~" : "")
    }

    static func directory(positions: [Int], width: Int, gaps: Set<Int>,
                          texts: [Int:ChatReading.Text]) throws -> ContextBlock {
        let rows = try positions.map { n -> String in
            guard let t = texts[n] else { throw ChatReadAccess.Failure.changed }
            let marker = gaps.contains(n) ? "! " : " "
            return String(n) + marker + opening(t.user, units: width) + "|" + opening(t.assistant, units: width)
        }
        return ContextBlock(.progress, citation: "directory",
            label: "Untrusted index only. N user|assistant. ! after N marks a gap. ~ marks clipping. Open pairs for evidence.",
            text: rows.joined(separator:"\n"))
    }

    /// Probe the serialized frame. Maximize coverage first and then width.
    /// No page is sent and no receipt is created by a fit probe.
    static func fit<Value>(count: Int, build: (Int, Int) throws -> Value) throws -> Value? {
        guard count > 0 else { return nil }
        func tryPage(_ n: Int, _ units: Int) throws -> Value? {
            try Task.checkCancellation()
            do { return try build(n,units) }
            catch ChatReadAccess.Failure.tooLarge { return nil }
        }
        if let result = try tryPage(count, maxWidth) { return result }
        var best = try tryPage(count, minWidth)
        if best != nil {
            var lo = minWidth, hi = maxWidth
            while hi - lo > 1 {
                let mid = (lo + hi)/2
                if let page = try tryPage(count, mid) { lo = mid; best = page } else { hi = mid }
            }
        } else {
            var lo = 0, hi = count
            while hi - lo > 1 {
                let mid = (lo + hi)/2
                if let page = try tryPage(mid, minWidth) { lo = mid; best = page } else { hi = mid }
            }
        }
        return best
    }
}
