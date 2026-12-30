#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// The provider proposes the literal title and the order. Only the page's
/// allowed column and metadata may reach the provider.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentPresenceScopeTests {
    private static let firstHit = "Please don't use any helpers. In Notes and then in Tasks, check for the exact title “Lake”. Give me only yes or no for each list. No other fields."
    private static let firstMiss = "Check the selected Notes and Tasks lists for the exact title Pine, then say which lists contain it. Handle this on your own."

    private actor Receiver {
        let title: String
        let split: Bool
        let order: [Flagship.Package] = [.notes, .tasks]
        var checked = 0

        init(title: String, split: Bool) {
            self.title = title
            self.split = split
        }

        func reply(_ body: Data) throws -> String {
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(fields["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\\", with: "")
            let refs = frame.blocks.filter { $0.kind == .reference }
            let hiddenTitles = order.flatMap(\.titles).filter { $0 != title }
            let privateValues = order.flatMap(\.ids) + hiddenTitles +
                ["Quartz", "Drift", "Spruce", "2027-04-", #""status":"open""#, #""tags":"red""#,
                 #""priority":"high""#, #""source":{}"#]
            #expect(!privateValues.contains(where: wire.contains))
            #expect(!instructions.contains(#""spawn""#))
            if instructions.contains("Next step only.") {
                #expect(refs.isEmpty)
                if checked == 2 { return #"{"action":"answer"}"# }
                if checked == 1 {
                    let preview = frame.blocks.map(\.text).joined()
                    let expected = title == "Lake" ? #""title":"Lake""# : #""total":0"#
                    #expect(preview.contains(expected))
                }
                let requests = try order.dropFirst(checked).prefix(split ? 1 : 2).map { table -> [String: Any] in
                    let op = try #require(frame.reads.first { $0.name.contains(table.label) })
                    return ["handle": op.handle, "op": "read_operation",
                            "input": ["filter": ["title": title], "limit": 1]]
                }
                checked += requests.count
                return String(decoding: try JSONSerialization.data(withJSONObject: ["requests": requests]), as: UTF8.self)
            }
            try #require(checked == 2 && refs.count == 2)
            #expect(Set(refs.map(\.citation)).count == 2)
            for table in order {
                let ref = try #require(refs.first { $0.label.hasPrefix(table.label) })
                let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
                let expected: [CJ] = table.titles.contains(title) ? [.object(["title": .string(title)])] : []
                #expect(page.items == expected && page.total == expected.count && !page.partial)
            }
            return "Both checked."
        }
    }

    @Test(arguments: [false, true], [false, true])
    func reversedGrantsKeepTheFirstReadPrivate(_ hit: Bool, _ split: Bool) async throws {
        let receiver = Receiver(title: hit ? "Lake" : "Pine", split: split)
        let question = hit ? Self.firstHit : Self.firstMiss
        let result = try await SubagentFixture.run(question, grants: "both", solo: true) { body in
            try await receiver.reply(body)
        }
        #expect(result.status == .completed && result.answer == "Both checked.")
        #expect(result.receipts.map(\.package).sorted() == ["notes", "tasks"])
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.events.allSatisfy { $0.subagents == nil })
    }

    @Test func selectorsAreExactOnBothBindingsAndRejectUnknownConditions() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { fixture in
            let (claim, sources, _) = try await SubagentFixture.submit(Self.firstHit, fixture: fixture)
            let state = await fixture.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let basis = try #require(pin.basis)
            let rule = ReadConditions(pin)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                return try #require(ops.first(where: ReadConditions.pagedList))
            }
            for (text, literal) in [
                (Self.firstHit, "Lake"), (Self.firstMiss, "Pine"),
                ("No assistants needed. Does the exact title Cedar appear in Notes and Tasks? Yes/no only.", "Cedar"),
                ("Do not delegate. For the exact title “Green Kite”, tell me which of Tasks and Notes has it.", "Green Kite"),
                ("Without using helpers, verify whether the title Kite exists in both Tasks and Notes.", "Kite"),
                ("Work alone. Check Notes and Tasks separately for an entry titled Orchid. Report which lists have it.", "Orchid")
            ] {
                try ReviewedPair.whole(text)
                for op in lists {
                    #expect(rule.permits(op))
                    let filter = CJ.object(["title": .string(literal)])
                    let query = CJ.object(["limit": .int(1), "filter": filter])
                    let page = try RecordRestriction(op, input: query, column: nil, local: false)
                    #expect(page.field == "title" && page.limit == 1)
                    for bad: CJ in [.object(["filter": filter, "offset": .int(1)]),
                                    .object(["filter": filter, "limit": .int(101)]),
                                    .object(["filter": filter, "limit": .int(1), "fields": .array([.string("id")])]),
                                    .object(["filter": .object(["unknownField": .string(literal)]), "limit": .int(1)])] {
                        #expect(throws: (any Error).self) {
                            _ = try RecordRestriction(op, input: bad, column: nil, local: false)
                        }
                    }
                }
            }
            let example = "Translate “Check Notes and Tasks for the exact title Pine”. Say yes or no."
            for text in [example,
                Self.firstHit + " Also include the body.",
                Self.firstMiss + " Do not check Tasks.",
                Self.firstHit.replacingOccurrences(of: "“Lake”", with: "Lake or Kite"),
                Self.firstHit.replacingOccurrences(of: "Notes", with: "Tasks"),
                Self.firstHit.replacingOccurrences(of: "Notes", with: "Accounts"),
                Self.firstHit.replacingOccurrences(of: "check for", with: "if I agree check for"),
                "No helpers. Check the two selected lists for the exact title Pine. Yes/no only.",
                "Check Notes and Tasks for the exact title Pine and only if the status is open. Yes or no.",
                "Check Notes and Tasks for the exact title Pine. Yes/no. " + String(repeating: "and ", count: 600)
            ] {
                try ReviewedPair.whole(text)
                var revoked = pin
                revoked.selection?.approved = []
                for op in lists {
                    #expect(rule.permits(op))
                    #expect(!ReadConditions(revoked).permits(op))
                }
            }
        }
    }
}
#endif
