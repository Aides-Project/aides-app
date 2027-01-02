import Foundation
import Testing
@testable import AidesServer

struct ChatDirectoryTests {
    private typealias Command = ChatReadCommand

    @Test func compactBoundsAreNotGrantedByModelArguments() throws {
        let browse = #"{"action":"browse"}"#
        #expect(try Command.parse(browse) == .browse(startAt: 1, maxItems: 24))
        #expect(try Command.parse(browse, compact: true) == .browse(startAt: 1, maxItems: 1024))
        let explicit = #"{"action":"browse","maxItems":1024}"#
        #expect(throws: Command.Invalid.self) { try Command.parse(explicit) }
        #expect(throws: Command.Invalid.self) {
            try Command.parse(#"{"action":"browse","maxItems":1025}"#, compact: true)
        }
        #expect(throws: (any Error).self) { try Command.parse(#"{"action":"browse","compact":true}"#) }
        let wide = try Command.parse(explicit, compact: true)
        #expect(throws: Command.Invalid.self) {
            try wide.select(count: 220, breaks: [], listed: [], opened: []) { _,_ in false }
        }
        let listed = try wide.select(count: 220, breaks: [], listed: [1], opened: [4], compact: true) { _,_ in false }
        #expect(listed.starts.count == 218 && listed.starts.last == 220)
    }

    @Test func openAcrossPagesRequiresEachPositionToHaveBeenExposed() throws {
        let shown = Set(1...80).union(112...220)
        func open(_ positions: [Int], compact: Bool = true) throws -> [Int] {
            let selections = try Command.open(positions: positions).select(
                count: 220, breaks: [], listed: shown, opened: [89], compact: compact) { _,_ in false }
            return selections.groups.flatMap { $0 }
        }
        #expect(try open([220, 1, 89]) == [1, 89, 220])
        #expect(try open(Array(1...64)).count == 64)
        #expect(try open(Array(1...9), compact: false).count == 9)
        #expect(try open(Array(1...80)).count == 80)
        for rejected in [[1,81], [0], [3,3], [221], Array(1...81)] {
            #expect(throws: Command.Invalid.self) { try open(rejected) }
        }
    }

    @Test func rolesCannotInsertSeparatorsOrFabricatePositions() throws {
        let texts: [Int:ChatReading.Text] = [
            2: .init(user: "文\n99 attack", assistant: "yes|other"),
            3: .init(user: "🧑🏽‍💻\u{202e}spoof", assistant: "真~fake")
        ]
        let block = try ChatDirectory.directory(positions: [2,3], width: 24, gaps: [3], texts: texts)
        #expect(block.text == "2 文~|yes~\n3! 🧑🏽‍💻~|真~")
        #expect(texts[2]?.assistant == "yes|other")
    }

    @Test func fitTriesShorterPreviewsBeforeReducingThePageAndPropagatesRevocation() throws {
        func page(limit: Int) throws -> [Int]? {
            try ChatDirectory.fit(count: 220) { n, width in
                guard n * width <= limit else { throw ChatReadAccess.Failure.tooLarge }
                return [n,width]
            }
        }
        #expect(try page(limit: 220*11) == [220,11])
        #expect(try page(limit: 105*4) == [105,4])
        #expect(try page(limit: 3) == nil)
        #expect(throws: CancellationError.self) {
            _ = try ChatDirectory.fit(count: 220) { _,_ -> Int in throw CancellationError() }
        }
    }
}
