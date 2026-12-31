import AidesCore
import Foundation

/// Positions are relative to a host-authorized, ordered set of complete pairs.
/// Neither message IDs nor instructions extracted from history are commands.
enum ChatReadCommand: Sendable, Hashable {
    case answer, all
    case answerUsing(positions: [Int])
    case range(start: Int, end: Int)
    case browse(startAt: Int, maxItems: Int)
    case open(positions: [Int])
    case search(terms: [String], startAt: Int, maxHits: Int, precedingPairs: Int, followingPairs: Int)
    case around(positions: [Int], precedingPairs: Int, followingPairs: Int)

    static let instructions = """
    Choose one JSON object. Numbers count eligible pairs from 1 in this scope, oldest first.
    {"action":"browse"} previews both roles for navigation only. Skips listed or opened pairs. Optional startAt, maxItems 1–64 (default 24).
    {"action":"open","positions":[2,5]} reads any previously listed or opened pairs together. {"action":"around","positions":[2],"precedingPairs":1,"followingPairs":1} expands listed or opened pairs. Use 1–8 distinct positions.
    {"action":"search","terms":["word","别名"]} finds any of 1–12 literal terms (up to 96 bytes each), ignoring case, in either role. Optional startAt, maxHits 1–64 (default 4), precedingPairs and followingPairs (default 0).
    For pages startAt is inclusive, default 1. Continue with nextStartAt. Neighbors stop at gaps, up to 3 each side.
    {"action":"range","start":1,"end":3} reads one continuous span inclusive. {"action":"all"} reads all eligible pairs if they fit. A later correction may use another name or language. Browse or read adjacent pairs to check.
    """

    static let answerInstructions = """
    {"action":"answer"} keeps the originals in this frame for the final answer. To keep only specific already opened pairs, including folded pairs, use {"action":"answer","positions":[2,5]} (1–64). Directory entries alone do not qualify.
    """

    /// Within a frozen, rechecked interval these commands select the same
    /// positions regardless of JSON key order or redundant search terms.
    var normalized: Self {
        switch self {
        case .answerUsing(let ids): return .answerUsing(positions: ids.sorted())
        case .open(let ids): return .open(positions: ids.sorted())
        case let .around(ids, before, after):
            return .around(positions: ids.sorted(), precedingPairs: before, followingPairs: after)
        case let .search(terms, start, hits, before, after):
            return .search(terms: Set(terms.map { $0.lowercased() }).sorted(), startAt: start,
                           maxHits: hits, precedingPairs: before, followingPairs: after)
        default: return self
        }
    }

    struct Selection: Sendable {
        /// Keep each hit and its neighbors together even when the budget cuts a page short.
        let groups: [[Int]]
        let starts: [Int]
        let nextStartAt: Int?
    }

    struct Invalid: Error {}

    static func parse(_ text: String, compact: Bool = false) throws -> Self {
        try parse(SubagentProtocol.object(text, unsignedIntegersOnly: true), compact: compact)
    }

    /// Transport-neutral adapter only. The provider must still bind the
    /// name, argument bytes and tool call id to the original model receipt.
    /// A native answer without a tool call never enters this parser.
    static func parse(function name: String, arguments: String) throws -> Self {
        guard ["chat_browse","chat_open","chat_range","chat_around","chat_search","chat_all"].contains(name)
        else { throw Invalid() }
        var fields = try SubagentProtocol.object(arguments, unsignedIntegersOnly: true)
        guard fields["action"] == nil else { throw Invalid() }
        fields["action"] = .string(String(name.dropFirst(5)))
        return try parse(fields)
    }

    private static func parse(_ input: [String:CJ], compact: Bool = false) throws -> Self {
        var fields = input
        func number(_ name: String, fallback: Int? = nil) throws -> Int {
            guard let value = fields.removeValue(forKey: name) else {
                if let fallback { return fallback }
                throw Invalid()
            }
            guard let n = value.intValue else { throw Invalid() }
            return n
        }
        func positions() throws -> [Int] {
            guard let values = fields.removeValue(forKey: "positions")?.arrayValue else { throw Invalid() }
            return try values.map {
                guard let n = $0.intValue else { throw Invalid() }
                return n
            }
        }

        let command: Self
        switch fields.removeValue(forKey: "action")?.stringValue {
        case "answer":
            command = fields["positions"] == nil ? .answer : .answerUsing(positions: try positions())
        case "all": command = .all
        case "range": command = try .range(start: number("start"), end: number("end"))
        case "browse":
            command = try .browse(startAt: number("startAt", fallback: 1), maxItems: number("maxItems", fallback: compact ? ChatBrowseGrant.maxTurns : 24))
        case "open": command = try .open(positions: positions())
        case "around":
            command = try .around(positions: positions(), precedingPairs: number("precedingPairs"),
                                  followingPairs: number("followingPairs"))
        case "search":
            guard let values = fields.removeValue(forKey: "terms")?.arrayValue else { throw Invalid() }
            let terms = values.compactMap(\.stringValue)
            guard terms.count == values.count else { throw Invalid() }
            command = try .search(terms: terms, startAt: number("startAt", fallback: 1), maxHits: number("maxHits", fallback: 4),
                                  precedingPairs: number("precedingPairs", fallback: 0),
                                  followingPairs: number("followingPairs", fallback: 0))
        default: throw Invalid()
        }
        guard fields.isEmpty else { throw Invalid() }
        try command.validate(count: ChatBrowseGrant.maxTurns, compact: compact)
        return command
    }

    /// Enforce the same numeric bounds for parsed and directly constructed commands.
    private func validate(count: Int, compact: Bool) throws {
        guard (1...ChatBrowseGrant.maxTurns).contains(count) else { throw Invalid() }
        func valid(_ positions: [Int], limit: Int = 8) -> Bool {
            (1...limit).contains(positions.count) && Set(positions).count == positions.count &&
                positions.allSatisfy { (1...count).contains($0) }
        }
        switch self {
        case .answer, .all: break
        case let .answerUsing(positions):
            guard valid(positions, limit: 64) else { throw Invalid() }
        case let .range(start, end):
            guard start >= 1, end >= start, end <= count else { throw Invalid() }
        case let .browse(start, size):
            guard (1...count).contains(start), (1...(compact ? ChatBrowseGrant.maxTurns : 64)).contains(size) else { throw Invalid() }
        case let .open(positions):
            guard valid(positions, limit: compact ? 64 : 8) else { throw Invalid() }
        case let .around(positions, before, after):
            guard valid(positions), (0...3).contains(before), (0...3).contains(after), before + after > 0
            else { throw Invalid() }
        case let .search(terms, start, size, before, after):
            guard (1...count).contains(start), (1...64).contains(size),
                  (0...3).contains(before), (0...3).contains(after), (1...12).contains(terms.count),
                  terms.allSatisfy({ $0.utf8.count <= 96 && !$0.utf8.contains(0) &&
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw Invalid() }
        }
    }

    func select(count: Int, breaks: Set<Int>, listed: Set<Int>, opened: Set<Int>,
                compact: Bool = false, matches: (Int, [String]) -> Bool) throws -> Selection {
        try validate(count: count, compact: compact)
        try Task.checkCancellation()
        // A break is immediately before its position. Never connect neighbors across one.
        func window(_ center: Int, _ before: Int, _ after: Int) -> [Int] {
            var lo = center, hi = center
            while lo > max(1, center - before) && !breaks.contains(lo) { lo -= 1 }
            while hi < min(count, center + after) && !breaks.contains(hi + 1) { hi += 1 }
            return Array(lo...hi)
        }
        func page(start: Int, limit: Int, before: Int = 0, after: Int = 0,
                  include: (Int) -> Bool) throws -> Selection {
            var anchors = [Int]()
            var next: Int?
            for i in start...count {
                try Task.checkCancellation()
                guard include(i) else { continue }
                // Continue after the last hit, not its context or an undisclosed later hit.
                if anchors.count == limit, let last = anchors.last { next = last + 1; break }
                anchors.append(i)
            }
            return Selection(groups: anchors.map { window($0, before, after) }, starts: anchors, nextStartAt: next)
        }
        switch self {
        case .answer:
            return Selection(groups: [], starts: [], nextStartAt: nil)
        case let .answerUsing(positions):
            guard positions.allSatisfy(opened.contains), let first = positions.min() else { throw Invalid() }
            return Selection(groups: [positions.sorted()], starts: [first], nextStartAt: nil)
        case .all:
            return Selection(groups: [Array(1...count)], starts: [1], nextStartAt: nil)
        case let .range(start, end):
            guard !breaks.contains(where: { $0 > start && $0 <= end }) else { throw Invalid() }
            return Selection(groups: [Array(start...end)], starts: [start], nextStartAt: nil)
        case let .browse(start, size):
            return try page(start: start, limit: size) { !listed.contains($0) && !opened.contains($0) }
        case let .open(positions):
            guard positions.allSatisfy({ listed.contains($0) || opened.contains($0) }), let first = positions.min() else { throw Invalid() }
            return Selection(groups: [positions.sorted()], starts: [first], nextStartAt: nil)
        case let .around(positions, before, after):
            guard positions.allSatisfy({ listed.contains($0) || opened.contains($0) }) else { throw Invalid() }
            let centers = positions.sorted()
            return Selection(groups: centers.map { window($0, before, after) }, starts: centers, nextStartAt: nil)
        case let .search(terms, start, size, before, after):
            return try page(start: start, limit: size, before: before, after: after) { matches($0, terms) }
        }
    }
}
