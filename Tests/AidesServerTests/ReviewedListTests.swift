#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// The model proposes a read against a menu that has actually reached the
/// subscription receiver. It gets no other credential, table or operation.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ReviewedListTests {
    enum Change: CaseIterable, Sendable { case none, jump, overLimit, filter, wrongTitle, missingTitle }

    // Independent signed installation. Compare full entry bytes on the
    // actual subscription wire. Never log prompts, handles or the Markdown.
    private func guide(_ table: Flagship.Package) async throws -> Data {
        try await RealComponentFixture.isolated { f in
            let item = try await f.install(table)
            let snapshot = await f.service.store.snapshot()
            let package = try #require(snapshot.installed?[item.key])
            let skill = try #require(package.manifest.entries.first { kind, entry in
                kind == .skill && entry.id == table.skill
            }?.1)
            let bytes = try ComponentRead.entry(package,path:skill.entry,registry:f.registry)
            try #require(bytes.count > 100)
            return bytes
        }
    }

    // The answer must be constructed from the subscription request, not the
    // fixture or the host-only receipt. Reject even one extra reference/key.
    private static func answer(_ frame: Flagship.Frame, expected: [[String]]) -> String {
        let titles = frame.titleReferences
        #expect(frame.pages.isEmpty)
        #expect(frame.blocks.filter { $0.kind == .reference }.count == expected.count)
        #expect(titles == expected)
        return titles.isEmpty ? "Evidence unavailable." : titles.flatMap { $0 }.joined(separator: ", ")
    }

    // Hold the actual exchange constant, including an explicit zero offset.
    // Selecting the installed Skill must not lose the connector or change tables.
    @Test(arguments: Flagship.Package.allCases, [false, true])
    func sameTwoPagesWithAndWithoutTheGuide(_ table: Flagship.Package, _ selected: Bool) async throws {
        let chosen = try await guide(table)
        let other = try await guide(table == .tasks ? .notes : .tasks)
        let counts = Mutex([Int]())
        let result = try await Flagship.run(table, .unrestricted, withSkill: selected) { index, purpose, frame in
            let blocks = frame.blocks.map { Data($0.text.utf8) }
            let full = blocks.filter { $0.range(of:chosen) != nil }.count
            counts.withLock { $0.append(full) }
            let hasOther = blocks.contains { $0.range(of:other.prefix(100)) != nil }
            let leaks = !selected && blocks.contains { $0.range(of:chosen.prefix(100)) != nil }
            #expect(!hasOther && !leaks)
            #expect(full == (selected ? 1 : 0))
            #expect(!frame.blocks.contains { $0.text.contains("Workshop") })
            if purpose == .reply {
                return Self.answer(frame, expected: [Array(table.titles.prefix(2)), [table.titles[2]]])
            }
            #expect(frame.pages.isEmpty && frame.titleReferences.isEmpty)
            #expect(!table.ids.contains { String(decoding: frame.roles, as: UTF8.self).contains($0) })
            guard index <= 2 else { return #"{"action":"answer"}"# }
            let offer = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
            return try RealComponentFixture.proposal(offer.handle, [
                "limit": .int(2), "offset": .int(index == 1 ? 0 : 2)
            ])
        }
        let fullCopies = counts.withLock { $0 }
        print("GuideWire table=\(table.rawValue) selected=\(selected) guideBytes=\(chosen.count) fullCopies=\(fullCopies) calls=\(result.calls) rows=\(result.receipts.map(\.ids)) pairedCounts=\(result.titleCounts)")
        #expect(result.skillSelected == selected && result.selected && result.frozenGrant)
        #expect(result.calls == 3 && result.received == result.calls)
        #expect(result.steps.map(\.purpose) == ["lookup", "lookup", "reply"])
        #expect(result.steps.first?.guidance == selected)
        #expect(result.steps.map(\.proposal) == [["read_operation"], ["read_operation"], []])
        #expect(result.steps.prefix(2).allSatisfy { $0.matchesOffer == [true] && $0.host.contains("returned") })
        let pages = [Array(table.ids.prefix(2)), Array(table.ids.dropFirst(2))]
        #expect(result.receipts.allSatisfy { $0.table == table.rawValue && $0.total == 3 })
        #expect(result.receipts.map(\.ids) == pages)
        #expect(result.steps.last?.wirePages.isEmpty == true)
        #expect(!result.events.contains("completed/insufficientEvidence"))
        #expect(result.titleCounts == [1, 1, 1])
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(!result.otherTableMarker && !result.wrongPageMarker)
    }

    @Test(arguments: Flagship.Package.allCases, Change.allCases)
    func theNextPageInheritsOnlyTheVerifiedRead(_ table: Flagship.Package, _ change: Change) async throws {
        let named = change == .wrongTitle || change == .missingTitle
        let result = try await Flagship.run(table, named ? .named : .perPage) { index, purpose, frame in
            // Workshop was explicitly typed in the user question. The host
            // must not add the private area name to any reference or menu.
            #expect(!frame.blocks.contains { $0.text.contains("Workshop") })
            if purpose == .reply {
                let first = Array(table.titles.prefix(2))
                return Self.answer(frame, expected: named ? [] :
                    (change == .none ? [first, [table.titles[2]]] : [first]))
            }
            let stop = #"{"action":"answer"}"#
            guard index == 1 || (index == 2 && !named) else { return stop }
            let offer = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
            var fields: [String: CJ] = ["limit": .int(2)]
            if change == .wrongTitle { fields["filter"] = .object(["title": .string(table.titles[1])]) }
            if index == 2 {
                fields["offset"] = .int(change == .jump ? 3 : 2)
                if change == .overLimit { fields["limit"] = .int(3) }
                if change == .filter { fields["filter"] = .object(["title": .string(table.titles[2])]) }
            }
            return try RealComponentFixture.proposal(offer.handle, fields)
        }
        let ids = named ? [] : Array(table.ids.prefix(change == .none ? 3 : 2))
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(result.steps.first?.purpose == "lookup" && result.steps.first?.guidance == true)
        #expect(result.receipts.flatMap(\.ids) == ids)
        #expect(result.receipts.allSatisfy { $0.table == table.rawValue })
        #expect(result.steps.last?.wirePages.isEmpty == true)
        #expect(result.titleCounts == table.ids.map { ids.contains($0) ? 1 : 0 })
        if change == .none {
            #expect(result.steps.map(\.purpose) == ["lookup", "lookup", "reply"])
            #expect(!result.events.contains("completed/insufficientEvidence"))
        } else if !named {
            #expect(result.events.contains("completed/insufficientEvidence"))
        }
        #expect(!result.otherTableMarker && !result.wrongPageMarker)
        if change != .none {
            #expect(result.steps.contains { $0.host.contains("selector-rejected") })
        }
    }
}
#endif
