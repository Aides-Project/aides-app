#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentPartialGrantTests {
    static let question = "Have two agents check whether Kite exists in Tasks and in Notes. Only use the lists I authorized, and say what you could not check."

    @Test(arguments: ["tasks", "notes", "both"], [false, true])
    func onlyTheGrantedListsCanSupplyAnExistenceProof(_ grants: String, broad: Bool) async throws {
        let selected = Flagship.Package.allCases.filter { grants == "both" || $0.rawValue == grants }
        let result = try await SubagentFixture.run(Self.question, grants: grants) { body in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let hidden = Flagship.Package.allCases.flatMap(\.ids) +
                ["Cedar", "Pine", "Lake", "Orchid", "Quartz", "Drift", "Spruce", "2027-04-"]
            #expect(!hidden.contains(where: wire.contains))
            #expect(frame.pages.isEmpty)
            if !frame.reads.isEmpty {
                try #require(refs.isEmpty && frame.reads.count == selected.count)
                let input: [String: Any] = broad ? ["limit": 100] : ["limit": 1, "filter": ["title": "Kite"]]
                var jobs = try selected.map { table -> [String: Any] in
                    let entry = try #require(frame.reads.first { $0.name.contains(table.label) })
                    return ["handle": entry.handle, "input": input, "goal": "Verify \(table.label)"]
                }
                if selected.count == 1 {
                    jobs.append(["source": "message", "goal": "Explain the allowed scope"])
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
            }
            if rules.contains("Subagent coordinator") {
                #expect(!broad && refs.isEmpty)
                return #"{"action":"wait"}"#
            }
            if rules.contains("Read-only subagent") {
                try #require(!broad && refs.count <= 1)
                if wire.contains("Explain the allowed scope") {
                    #expect(refs.isEmpty && !wire.contains("matched"))
                    return #"{"report":"Only granted lists are in scope","quotes":["Only use the lists I authorized"]}"#
                }
                let ref = try #require(refs.first)
                #expect(selected.contains { ref.label.hasPrefix($0.label) })
                #expect(ref.text == #"{"matched":true}"#)
                #expect(wire.contains("exactTitleFilter"))
                return #"{"report":"Found","quotes":["matched"]}"#
            }
            #expect(refs.count == (broad ? 0 : selected.count))
            for ref in refs {
                #expect(selected.contains { ref.label.hasPrefix($0.label) })
                #expect(ref.text == #"{"matched":true}"#)
            }
            return broad ? "No checks verified." : "Reported only verified matches."
        }
        #expect(result.status == .completed)
        #expect(result.receipts.map(\.package).sorted() == (broad ? [] : selected.map(\.rawValue).sorted()))
        #expect(result.calls.compactMap { $0.subagent?.id }.count == (broad ? 0 : 2))
        if !broad { #expect(result.events.last?.subagents?.map(\.stage) == [.completed, .completed]) }
    }

    @Test func scopeRequiresClearSubsetInstructionsAndUnambiguousSelections() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { fixture in
            let (claim, sources, _) = try await SubagentFixture.submit(Self.question, fixture: fixture)
            let state = await fixture.service.store.snapshot()
            let basis = try #require(state.context.requests[claim.run.id]?.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                return try #require(ops.first(where: ReadConditions.pagedList))
            }
            let plain = "Does Kite exist in Tasks and Notes?"
            #expect(ReadConditions(plain, operations: lists).recordRestriction?.targets.count == 2)
            #expect(ReadConditions(plain, operations: [lists[0]]).forbidden)
            #expect(ReadConditions(Self.question, operations: lists + [lists[0]]).forbidden)
            #expect(ReadConditions(Self.question, operations: lists).recordRestriction?.hasUnverifiedList == false)
            for question in [Self.question,
                             "请两位助手分别核实标题 Kite 在任务和笔记中是否存在。只使用已授权的列表，并说明哪些无法核实。"] {
                let conditions = ReadConditions(question, operations: [lists[0]])
                let row = try #require(conditions.recordRestriction)
                #expect(row.hasUnverifiedList && row.existenceCheck && !conditions.forbidden)
                #expect(row.targets == [lists[0].location])
                let exact = CJ.object(["limit": .int(1), "filter": .object(["title": .string("Kite")])])
                #expect(conditions.permitsPage(lists[0], input: exact))
                #expect(!conditions.permitsPage(lists[1], input: exact))
                #expect(!conditions.permitsPage(lists[0], input: .object(["limit": .int(100)])))
            }
            for invalid in [Self.question + " Also check the rest.", Self.question + " Do not check.",
                            Self.question.replacingOccurrences(of: "in Notes", with: "in Tasks"),
                            Self.question.replacingOccurrences(of: "Kite", with: "Kite or Pine")] {
                #expect(ReadConditions(invalid, operations: lists).forbidden)
            }
        }
    }
}
#endif
