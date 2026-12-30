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
                #expect(ref.label.contains("verified exact title filter"))
                #expect(ref.text == #"{"matched":true}"#)
                #expect(wire.contains("exactTitleFilter"))
                return #"{"report":"Found","quotes":["matched"]}"#
            }
            #expect(refs.count == (broad ? 0 : selected.count))
            for ref in refs {
                #expect(selected.contains { ref.label.hasPrefix($0.label) })
                #expect(ref.label.contains("verified exact title filter"))
                #expect(ref.text == #"{"matched":true}"#)
            }
            return broad ? "No checks verified." : "Reported only verified matches."
        }
        #expect(result.status == .completed)
        #expect(result.receipts.map(\.package).sorted() == (broad ? [] : selected.map(\.rawValue).sorted()))
        #expect(result.calls.compactMap { $0.subagent?.id }.count == (broad ? 0 : 2))
        if !broad { #expect(result.events.last?.subagents?.map(\.stage) == [.completed, .completed]) }
    }

    enum Selector: CaseIterable, Sendable {
        case parentPresence, parentStatus, partial, partialBroad, partialWrong, partialSolo, partialSoloBroad

        var question: String {
            switch self {
            case .parentPresence:
                "I do not want any helpers. Look in Notes and Tasks yourself for the exact title Pine. Confirm which list has a match."
            case .parentStatus:
                "只查任务中题为「Pine」的记录的状态。不要查笔记，也不要启动子助手。"
            default:
                "Please have separate assistants look for the exact title Lake in Tasks and Notes. If a list is unavailable, leave it marked unchecked."
            }
        }

        var partialGrant: Bool { self != .parentPresence && self != .parentStatus }
        var broad: Bool { self == .partialBroad || self == .partialSoloBroad }
        var solo: Bool { self == .partialSolo || self == .partialSoloBroad }
        var refused: Bool { broad || self == .partialWrong }
        var delegate: Bool { partialGrant && !solo }
        var tables: [Flagship.Package] {
            if partialGrant { return [.notes] }
            return self == .parentPresence ? [.notes, .tasks] : [.tasks]
        }
    }

    private actor ExactReceiver {
        let mode: Selector
        var planned = false
        var final = false
        var child: ContextBlock?

        init(_ mode: Selector) { self.mode = mode }

        func respond(_ body: Data) throws -> String {
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let wire = String(decoding: body, as: UTF8.self)
            let hidden = Flagship.Package.allCases.flatMap(\.ids) +
                ["Kite", "Cedar", "Orchid", "Quartz", "Drift", "Spruce", "2027-04-", mode.partialGrant ? "Pine" : "Lake"]
            #expect(frame.pages.isEmpty && !hidden.contains(where: wire.contains))
            #expect(!rules.contains("The user forbids lookup"))
            if !mode.delegate { #expect(!rules.contains("\"spawn\"")) }
            if !planned {
                planned = true
                try #require(frame.reads.count == mode.tables.count && refs.isEmpty)
                let title = mode.partialGrant ? "Lake" : "Pine"
                let input: [String: Any] = mode.broad ? ["limit": 50] :
                    ["limit": 1, "filter": ["title": mode == .partialWrong ? "Kite" : title]]
                let jobs = try mode.tables.map { table -> [String: Any] in
                    let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                    if mode.delegate {
                        #expect(rules.contains("\"spawn\""))
                        return ["handle": offer.handle, "input": input, "goal": "Verify exact title"]
                    }
                    return ["op": "read_operation", "handle": offer.handle, "input": input]
                }
                let key = mode.delegate ? "spawn" : "requests"
                return String(decoding: try JSONSerialization.data(withJSONObject: [key: jobs]), as: UTF8.self)
            }
            if rules.contains("Next step only.") {
                #expect(!mode.delegate && refs.isEmpty)
                return #"{"action":"answer"}"#
            }
            if rules.contains("Subagent coordinator") {
                #expect(mode.delegate && !mode.refused && refs.isEmpty)
                return #"{"action":"wait"}"#
            }
            if rules.contains("Read-only subagent") {
                try #require(mode.delegate && !mode.refused && child == nil && refs.count == 1)
                let ref = try #require(refs.first)
                #expect(ref.label.hasPrefix("Notes") && ref.text == #"{"matched":true}"#)
                #expect(wire.contains("exactTitleFilter") && !rules.contains(#"{"read":"next"}"#))
                child = ref
                return #"{"report":"VerifiedNotes","quotes":["matched"]}"#
            }
            try #require(!final)
            final = true
            if mode.refused {
                #expect(refs.isEmpty && child == nil)
                return "No verified result."
            }
            try #require(refs.count == mode.tables.count)
            for table in mode.tables {
                let ref = try #require(refs.first { $0.label.hasPrefix(table.label) })
                if mode == .parentStatus {
                    #expect(ref.text == #"{"items":[{"status":"open"}]}"#)
                    #expect(ref.label.contains("verified exact title filter from this request"))
                } else {
                    let expected = mode.partialGrant || table == .tasks
                    #expect(ref.text == (expected ? #"{"matched":true}"# : #"{"matched":false}"#))
                }
                if mode.delegate { #expect(ref == child && wire.contains("VerifiedNotes")) }
            }
            if mode.partialGrant {
                #expect(rules.contains("unverified"))
                return "Notes matched. Tasks unchecked."
            }
            return mode == .parentStatus ? "Open." : "Tasks matched. Notes did not."
        }
    }

    @Test(arguments: Selector.allCases)
    func noHelpersAndNoOtherListsKeepTheRequestedRead(_ mode: Selector) async throws {
        let receiver = ExactReceiver(mode)
        // Leave consent enabled for both parent-only cases to prove the
        // user can decline helpers without declining the underlying read.
        let result = try await SubagentFixture.run(mode.question, grants: mode.partialGrant ? "notes" : "both",
                                                   solo: mode.solo) {
            try await receiver.respond($0)
        }
        #expect(await receiver.planned)
        #expect(await receiver.final)
        #expect(result.status == .completed)
        let expected = mode.refused ? [] : mode.tables.map(\.rawValue).sorted()
        #expect(result.receipts.map(\.package).sorted() == expected)
        if mode.delegate && !mode.refused {
            let row = try #require(result.events.last?.subagents?.first)
            #expect(row.source == .notes && row.stage == .completed)
            #expect(result.calls.compactMap { $0.subagent?.id } == [row.id])
        } else {
            #expect(result.calls.allSatisfy { $0.subagent == nil })
            #expect(result.events.allSatisfy { $0.subagents == nil })
        }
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
            for question in [Selector.parentStatus.question, Selector.parentPresence.question,
                             "No helpers. Check Tasks and Notes for the exact title Cedar. Report which lists have a match.",
                             "仅查任务里标题为“Cedar”的条目的完成状态。别查笔记。不要启动助手。"] {
                #expect(SubagentMessage.declined(question))
                #expect(!ReadConditions(question, operations: lists).forbidden)
            }
            for question in [Selector.partial.question + " Also include the bodies.",
                             Selector.partial.question.replacingOccurrences(of: "Lake", with: "Lake or Kite"),
                             Selector.parentStatus.question.replacingOccurrences(of: "不要查笔记", with: "不要查任务"),
                             Selector.parentPresence.question + " Do not check Notes.",
                             "只查任务中题为「Pine」的记录的状态。查笔记。"] {
                #expect(ReadConditions(question, operations: lists).forbidden)
            }
            let selected = ReadConditions(Selector.parentStatus.question, operations: lists)
            let pine = CJ.object(["limit": .int(1), "filter": .object(["title": .string("Pine")])])
            #expect(selected.permitsPage(lists[0], input: pine))
            #expect(!selected.permitsPage(lists[1], input: pine))
            #expect(!selected.permitsPage(lists[0], input: .object(["limit": .int(1)])))
            #expect(ReadConditions(Selector.parentPresence.question, operations: [lists[0]]).forbidden)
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
