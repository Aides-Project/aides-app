import Foundation
import Testing
@testable import AidesServer

struct ChatReadCommandTests {
    private typealias Command = ChatReadCommand

    @Test func functionAndTextUseTheSameBounds() throws {
        #expect(try Command.parse(function:"chat_open",arguments:#"{"positions":[2,6]}"#) == .open(positions:[2,6]))
        #expect(try Command.parse(function:"chat_all",arguments:"{}") == .all)
        for body in [#"{"action":"all"}"#, #"{"start":5,"end":2}"#, #"{"start":1,"start":3,"end":4}"#] {
            #expect(throws:(any Error).self) { try Command.parse(function:"chat_range",arguments:body) }
        }
        #expect(throws:(any Error).self) { try Command.parse(function:"other_chat_all",arguments:"{}") }
    }

    @Test func strictCommandShape() throws {
        #expect(try Command.parse(#"{"action":"browse"}"#) == .browse(startAt: 1, maxItems: 24))
        #expect(try Command.parse(#"{"action":"search","terms":["a.b","靛蓝"]}"#) ==
            .search(terms: ["a.b","靛蓝"], startAt: 1, maxHits: 4, precedingPairs: 0, followingPairs: 0))
        for text in [
            #"{"action":"answer","act\u0069on":"all"}"#,
            #"{"action":"all"}{"action":"answer"}"#,
            #"{"action":"all"} Done"#,
            #"{"action":"answer","scope":"other"}"#,
            #"{"action":"write"}"#,
            #"{"action":"range","start":1,"end":0}"#,
            #"{"action":"browse","maxItems":65}"#,
            #"{"action":"browse","maxItems":null}"#,
            #"{"action":"browse","startAt":false}"#,
            #"{"action":"search","terms":[" "],"maxHits":4}"#,
            #"{"action":"search","terms":["a",2]}"#,
            #"{"action":"search","terms":["a"],"after":2}"#,
            #"{"action":"search","terms":["a"],"followingPairs":-0}"#,
            #"{"action":"search","terms":["a"],"maxHits":1e0}"#,
            #"{"action":"search","terms":["a"],"startAt":1.00000000000000000001}"#,
            #"{"action":"open","positions":[true]}"#,
            #"{"action":"open","positions":[1,1]}"#,
            #"{"action":"around","positions":[2],"precedingPairs":1,"followingPairs":4}"#,
            #"{"action":"search","terms":[""# + String(repeating: "字", count: 33) + #""]}"#
        ] {
            #expect(throws: (any Error).self) { try Command.parse(text) }
        }
    }

    @Test func positionsAreBoundByThisSelectionAndItsPriorReads() throws {
        let numbers = Array(1...1024)
        let wire = numbers.map(String.init).joined(separator: ", ")
        try #require(wire.utf8.count > 4096)
        let answer = try Command.parse(#"{"action":"answer","positions":[\#(wire)]}"#)
        let open = try Command.parse(#"{"action":"open","positions":[\#(wire)]}"#)
        let approved = Set(numbers)
        let opened = Set(numbers.dropLast())
        func select(_ command: Command, opened: Set<Int>) throws -> [[Int]] {
            try command.select(count: numbers.count, breaks: [], listed: approved, opened: opened) { _,_ in false }.groups
        }
        #expect(try select(open, opened: opened) == [numbers])
        #expect(throws: Command.Invalid.self) { try select(answer, opened: opened) }
        #expect(try select(answer, opened: approved) == [numbers])
        #expect(throws: (any Error).self) {
            try Command.parse(#"{"action":"open","positions":[\#(wire),1025]}"#)
        }
    }

    @Test func scopeAndDirectoryAreCheckedBeforeAnyScan() throws {
        var scans = 0
        func choose(_ command: Command) throws -> Command.Selection {
            try command.select(count: 7, breaks: [4], listed: [2,5], opened: [1]) { _,_ in
                scans += 1
                return true
            }
        }
        #expect(try choose(.answer).groups.isEmpty)
        #expect(try choose(.all).groups == [Array(1...7)])
        #expect(try choose(.range(start: 4, end: 7)).groups == [[4,5,6,7]])
        #expect(try choose(.open(positions: [5,2,1])).groups == [[1,2,5]])
        let page = try choose(.browse(startAt: 1, maxItems: 2))
        #expect(page.groups == [[3],[4]])
        #expect(page.starts == [3,4])
        #expect(page.nextStartAt == 5)
        let next = try choose(.browse(startAt: 5, maxItems: 2))
        #expect(next.groups == [[6],[7]])
        #expect(next.nextStartAt == nil)
        for command: Command in [
            .range(start: 3, end: 4), .range(start: 1, end: .max),
            .browse(startAt: 8, maxItems: 1), .open(positions: [2,3]), .open(positions: [7]),
            .around(positions: [6], precedingPairs: 1, followingPairs: 1),
            .search(terms: ["a"], startAt: 8, maxHits: 4, precedingPairs: 0, followingPairs: 1),
            .search(terms: ["a"], startAt: 1, maxHits: 4, precedingPairs: .max, followingPairs: 1)
        ] {
            #expect(throws: Command.Invalid.self) { try choose(command) }
        }
        #expect(scans == 0)
    }

    @Test func keepHitContextAtomicAndRespectGaps() throws {
        let command = try Command.parse(#"{"action":"search","terms":["Seal"],"maxHits":2,"startAt":2,"precedingPairs":2,"followingPairs":3}"#)
        var visited = [Int]()
        let page = try command.select(count: 10, breaks: [4,8], listed: [], opened: [2]) { position, terms in
            visited.append(position)
            return terms == ["Seal"] && [3,4,9].contains(position)
        }
        #expect(visited == Array(2...9))
        #expect(page.starts == [3,4])
        #expect(page.groups == [[1,2,3],[4,5,6,7]])
        #expect(page.nextStartAt == 5)
        let around = try Command.parse(#"{"action":"around","positions":[8,3],"precedingPairs":3,"followingPairs":2}"#)
        let windows = try around.select(count: 9, breaks: [4,8], listed: [3], opened: [8]) { _,_ in false }
        #expect(windows.starts == [3,8])
        #expect(windows.groups == [[1,2,3],[8,9]])
        let empty = try command.select(count: 10, breaks: [], listed: [], opened: []) { _,_ in false }
        #expect(empty.groups.isEmpty && empty.starts.isEmpty && empty.nextStartAt == nil)
    }
}
