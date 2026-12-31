import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TurnHistoryPagesTests {
    private func history(_ f: LookupFixture, local: Bool = true) -> ChatHistory {
        let chat = f.state.app.chats[0]
        return ChatHistory(f.state, chat: chat, before: chat.messages.count - 1, work: f.work, local: local)
    }

    private func query(_ literal: String, _ offset: Int? = nil) -> Lookup {
        Lookup(op: .search_history, handle: nil, query: literal, filter: nil, offset: offset)
    }

    @Test func eligiblePairsAndLiteralPagesStayInOneAttempt() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let pairs = (0..<10).flatMap { n in
            [Message("Atlas request \(n)", role: .user), Message("Atlas reply \(n)", role: .assistant)]
        }
        let recent = (0..<4).flatMap { n in
            [Message("Recent \(n)", role: .user), Message(String(repeating: "abc ", count: 1600), role: .assistant)]
        }
        f.state.app.chats[0].messages.insert(contentsOf: pairs + recent, at: 0)
        let prior = history(f)
        let excluded = pairs[18].id
        let ids = pairs.reversed().map(\.id).filter { $0 != excluded }
        var pages = TurnReadingPages()
        #expect(throws: LookupFailure.self) {
            try pages.historyPage(query("*", 8), in: prior, excluding: excluded, sequence: 0)
        }
        let first = try pages.historyPage(query("*"), in: prior, excluding: excluded, sequence: 0)
        #expect(first.map(\.id) == Array(ids.prefix(8)))
        #expect(first.map(\.role).contains(.user) && first.map(\.role).contains(.assistant))
        #expect(pages.historyPages.directoryStatus.contains("next offset 8"))
        #expect(throws: LookupFailure.self) {
            try pages.historyPage(query("Atlas", 8), in: prior, excluding: excluded, sequence: 0)
        }
        #expect(throws: LookupFailure.self) {
            try pages.historyPage(query("*", 8), in: prior, excluding: nil, sequence: 0)
        }
        #expect(throws: LookupFailure.self) {
            try pages.historyPage(query("*", 8), in: prior, excluding: excluded, sequence: 1)
        }
        let second = try pages.historyPage(query("*", 8), in: prior, excluding: excluded, sequence: 0)
        let last = try pages.historyPage(query("*", 16), in: prior, excluding: excluded, sequence: 0)
        #expect((first + second + last).map(\.id) == ids)
        #expect(pages.historyPages.directoryStatus.contains("previous offset 8") && !pages.historyPages.moreMatches)
        #expect(try pages.historyPage(query("*", 8), in: prior, excluding: excluded, sequence: 0) == second)
        let matches = try pages.historyPage(query("Atlas"), in: prior, excluding: excluded, sequence: 0)
        #expect(matches == first)
        #expect(throws: LookupFailure.self) {
            try pages.historyPage(query("atlas", 8), in: prior, excluding: excluded, sequence: 0)
        }
        #expect(try pages.historyPage(query("Atlas", 8), in: prior, excluding: excluded, sequence: 0) == second)

        var changed = f
        changed.state.app.chats[0].messages[0] = Message("Atlas changed", role: .user,
                                                        now: pairs[0].createdAt, id: pairs[0].id)
        var revoked = f
        revoked.state.app.chats[0].messages.removeFirst(2)
        var retry = f
        retry.state.context.requests[f.work.id]?.attemptID = UUID()
        for invalid in [history(changed), history(revoked), history(retry), history(f, local: false)] {
            #expect(throws: LookupFailure.self) {
                try pages.historyPage(query("Atlas", 16), in: invalid, excluding: excluded, sequence: 0)
            }
        }
        var legacy = f
        legacy.state.context.requests[f.work.id]?.basis?.ordinaryToolsVersion = 1
        var old = TurnReadingPages()
        #expect(throws: LookupFailure.self) {
            try old.historyPage(query("*"), in: history(legacy), excluding: nil, sequence: 0)
        }
        #expect(throws: LookupFailure.self) {
            try old.historyPage(query("Atlas", 0), in: history(legacy), excluding: nil, sequence: 0)
        }
    }

    @Test(arguments: ["👩🏽‍🎨", "中", "e\u{301}", "A" + String(repeating: "\u{301}", count: 2300)])
    func exactByteRangesAndLegacyLocations(_ edge: String) throws {
        let text = String(repeating: "a", count: 4095) + edge + String(repeating: "较早的片段。", count: 290)
        let original = Message(text, role: .assistant)
        let hit = HistoryExcerpt(original, version: 8, matching: "*")
        #expect(hit.navigation.contains("[0,96)"))
        #expect(hit.preview != text)
        let legacy = try hit.expanded(offset: nil)
        #expect(HistoryExcerpt(restoring: original, version: 8, at: legacy.location)?.text == legacy.text)
        #expect(throws: LookupFailure.self) { try hit.expanded(offset: -1) }
        #expect(throws: LookupFailure.self) { try hit.expanded(offset: text.utf8.count) }
        #expect(throws: LookupFailure.self) { try hit.expanded(offset: Int.max) }
        let changed = Message(text + "changed", role: .assistant, id: original.id)
        var bytes = Data()
        while bytes.count < text.utf8.count {
            let page = try hit.expanded(offset: bytes.count)
            let count = page.text.utf8.count
            try #require((1...4096).contains(count))
            #expect(page.pageLabel.contains("[\(bytes.count),\(bytes.count + count))"))
            #expect(!page.text.contains("\u{fffd}"))
            #expect(HistoryExcerpt(restoring: original, version: 8, at: page.location)?.text == page.text)
            #expect(HistoryExcerpt(restoring: original, version: 9, at: page.location) == nil)
            #expect(HistoryExcerpt(restoring: changed, version: 8, at: page.location) == nil)
            bytes.append(contentsOf: page.text.utf8)
            #expect(page.nextOffset == (bytes.count < text.utf8.count ? bytes.count : nil))
        }
        #expect(bytes == Data(text.utf8))
    }

    @Test func askingAgainReissuesAWindowButNeverAnOldAttemptCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let rows = (1...17).map { Message("Entry-\($0)-Atlas", role: .user) }
        f.state.app.chats[0].messages.insert(contentsOf: rows, at: 0)
        var turn = try await f.session()
        let live = fixedState(f.state)
        let first = #"{"requests":[{"op":"search_history","query":"Atlas"}]}"#
        let next = #"{"requests":[{"op":"search_history","query":"Atlas","offset":8}]}"#
        let stale = #"{"requests":[{"op":"read_history","handle":"h1"}]}"#
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(first, latest: live)
        let catalog = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(catalog.contains("Entry-17-Atlas") && !catalog.contains("Entry-9-Atlas"))
        let repeated = try await turn.evaluate(first, latest: live)
        #expect(repeated.duplicateOnly && turn.reads == 1)
        _ = try await turn.evaluate(next, latest: live)
        let other = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(!other.contains("Entry-17-Atlas") && other.contains("Entry-9-Atlas"))
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(stale, latest: live) }
        _ = try await turn.evaluate(first, latest: live)
        let back = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(back.contains("Entry-17-Atlas") && !back.contains("Entry-9-Atlas"))
        var resumed = try await f.retry(from: turn.evidence(), consumed: turn.calls)
        var state = f.state
        state.context.requests[f.work.id] = resumed.request
        let recovered = try resumed.plan(.lookup, model: f.model).input.reviewableText()
        #expect(recovered.contains("h9-") && !recovered.contains("h1-"))
        await #expect(throws: LookupFailure.self) { try await resumed.evaluate(stale, latest: fixedState(state)) }
        await #expect(throws: LookupFailure.self) { try await resumed.evaluate(next, latest: fixedState(state)) }
        _ = try await resumed.evaluate(first, latest: fixedState(state))
        let restarted = try resumed.plan(.lookup, model: f.model).input.reviewableText()
        #expect(restarted.contains("next offset 8"))
    }

    @Test(arguments: [16_384, 32_768])
    func escapedBatchRetainsItsLatestPageAndEveryCursor(_ window: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        var model = f.model
        model.contextLength = window
        let messages = (1...3).map { n in
            Message("P\(n)" + String(repeating: "\\\"", count: 2043) + "MARKER0\(n)" + "UNREAD0\(n)", role: .user)
        }
        f.state.app.chats[0].messages.insert(contentsOf: messages, at: 0)
        let live = fixedState(f.state)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"*"}]}"#, latest: live)
        let directory = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(!directory.contains("MARKER0"))
        let open = #"{"requests":[{"op":"read_history","handle":"h1","offset":0},{"op":"read_history","handle":"h2","offset":0},{"op":"read_history","handle":"h3","offset":0}]}"#
        _ = try await turn.evaluate(open, latest: live)
        let next = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(next.contains("MARKER01") && !next.contains("UNREAD0"))
        #expect(next.components(separatedBy: "next offset 4096").count == 4)
        let more = #"{"requests":[{"op":"read_history","handle":"h2","offset":4096}]}"#
        _ = try await turn.evaluate(more, latest: live)
        let last = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(last.contains("UNREAD02") && !last.contains("UNREAD01") && !last.contains("UNREAD03"))
    }

    @Test(arguments: [16_384, 32_768])
    func actualLookupOpensLaterBytesAndRechecksTheGrant(_ window: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        var model = f.model
        model.contextLength = window
        let original = Message("Atlas" + String(repeating: "a", count: 4090) +
            "中" + String(repeating: "b", count: 4090) + " revised to R73.", role: .user)
        f.state.app.chats[0].messages.insert(original, at: 0)
        var turn = try await f.session()
        let live = fixedState(f.state)
        let first = try turn.plan(.lookup, model: model)
        #expect(try !first.input.reviewableText().contains("R73"))
        let search = #"{"requests":[{"op":"search_history","query":"*"}]}"#
        let survey = try await turn.evaluate(search, latest: live)
        #expect(survey.verified == 0)
        let withoutOpen = try turn.plan(.reply, model: model)
        #expect(!withoutOpen.trace.sources.contains { $0.location.id == original.id })
        let listing = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(listing.contains("h1") && listing.contains("preview") && !listing.contains("R73"))
        func read(_ offset: Int) -> String {
            #"{"requests":[{"op":"read_history","handle":"h1","offset":\#(offset)}]}"#
        }
        for forged in [1, 4095, 4096, Int.max] {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(read(forged), latest: live) }
        }
        #expect(turn.reads == 1)
        _ = try await turn.evaluate(read(0), latest: live)
        let menu = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(menu.contains("next offset 4095") && !menu.contains("R73"))
        var revoked = f.state
        revoked.app.chats[0].messages.removeFirst()
        await #expect(throws: (any Error).self) { try await turn.evaluate(read(4095), latest: fixedState(revoked)) }
        _ = try await turn.evaluate(read(4095), latest: live)
        _ = try turn.plan(.lookup, model: model)
        _ = try await turn.evaluate(read(8191), latest: live)
        #expect(turn.reads == 4 && turn.calls == 4)
        let feedback = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(feedback.contains("R73") && !feedback.contains(String(repeating: "b", count: 4090)))
        let proof = try turn.evidence()
        let encoded = String(decoding: try AppJSON.encoder().encode(proof), as: UTF8.self)
        #expect(!encoded.contains("R73") && !encoded.contains("Atlas") && !encoded.contains("\"h1\""))
        let plan = try turn.plan(.reply, model: model)
        let originalPages = plan.trace.sources.filter { $0.location.id == original.id }
        #expect(originalPages.count == 3)
        #expect(originalPages.allSatisfy { $0.location.position.hasPrefix("bytes/") })
        let raw = plan.input.blocks.filter { $0.kind == .history }.map(\.text).joined()
        #expect(raw.utf8.elementsEqual(original.text.utf8))
        try plan.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        #expect(throws: (any Error).self) { try plan.dependencies.validate(f.pin, state: revoked, registry: f.registry) }
        var resumed = try await f.retry(from: proof, consumed: 4)
        let restored = try resumed.plan(.reply, model: model)
        #expect(restored.trace.sources.map(\.location) == plan.trace.sources.map(\.location))
        #expect(try restored.input.reviewableText().contains("R73"))
        await #expect(throws: (any Error).self) { try await f.retry(from: proof, consumed: 4, current: revoked) }
    }
}
