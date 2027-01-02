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
    func onlyGrantedListsCanSupplyFilteredRows(_ grants: String, broad: Bool) async throws {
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
            #expect(frame.pages.allSatisfy { $0.ids.isEmpty })
            if !frame.reads.isEmpty {
                try #require(refs.isEmpty && frame.reads.count == selected.count)
                let input: [String: Any] = broad ? ["limit": 501] : ["limit": 1, "filter": ["title": "Kite"]]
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
                let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
                #expect(page.items == [.object(["title": .string("Kite")])])
                return #"{"report":"Found","quotes":["Kite"]}"#
            }
            #expect(refs.count == (broad ? 0 : selected.count))
            for ref in refs {
                #expect(selected.contains { ref.label.hasPrefix($0.label) })
                let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
                #expect(page.items == [.object(["title": .string("Kite")])])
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
        var solo: Bool { !partialGrant || self == .partialSolo || self == .partialSoloBroad }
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
            #expect(frame.pages.allSatisfy { $0.ids.isEmpty } && !hidden.contains(where: wire.contains))
            #expect(!rules.contains("The user forbids lookup"))
            if !mode.delegate { #expect(!rules.contains("\"spawn\"")) }
            if !planned {
                planned = true
                let available = mode.solo ? Flagship.Package.allCases : mode.tables
                try #require(frame.reads.count == available.count && refs.isEmpty)
                for table in available { #expect(frame.reads.contains { $0.name.contains(table.label) }) }
                let title = mode.partialGrant ? "Lake" : "Pine"
                let input: [String: Any] = mode.broad ? ["limit": 501] :
                    ["limit": 1, "filter": [mode == .partialWrong ? "undeclared" : "title": title]]
                let jobs = try mode.tables.map { table -> [String: Any] in
                    let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                    if mode.delegate {
                        #expect(rules.contains("\"spawn\""))
                        return ["handle": offer.handle, "input": input, "goal": "Verify exact title"]
                    }
                    if mode == .parentStatus {
                        return ["op": "read_operation", "handle": offer.handle, "input": input, "column": "status"]
                    }
                    return ["op": "read_operation", "handle": offer.handle, "input": input]
                }
                let key = mode.delegate ? "spawn" : "requests"
                return String(decoding: try JSONSerialization.data(withJSONObject: [key: jobs]), as: UTF8.self)
            }
            // The coordinator also accepts "answer", but has no read menu.
            if rules.contains("Subagent coordinator") {
                #expect(mode.delegate && !mode.refused && refs.isEmpty && frame.offers.isEmpty)
                return #"{"action":"wait"}"#
            }
            if Flagship.Frame.isLookup(rules) {
                #expect(!mode.delegate && refs.isEmpty)
                return #"{"action":"answer"}"#
            }
            if rules.contains("Read-only subagent") {
                try #require(mode.delegate && !mode.refused && child == nil && refs.count == 1)
                let ref = try #require(refs.first)
                let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
                #expect(ref.label.hasPrefix("Notes"))
                #expect(page.items == [.object(["title": .string("Lake")])])
                #expect(!rules.contains(#"{"read":"next"}"#))
                child = ref
                return #"{"report":"VerifiedNotes","quotes":["Lake"]}"#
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
                let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
                if mode == .parentStatus {
                    #expect(page.items == [.object(["status": .string("open")])])
                } else {
                    let title = mode.partialGrant ? "Lake" : "Pine"
                    let expected: [CJ] = table.titles.contains(title) ? [.object(["title": .string(title)])] : []
                    #expect(page.items == expected && !page.partial)
                }
                if mode.delegate { #expect(ref == child && wire.contains("VerifiedNotes")) }
            }
            if mode.partialGrant {
                #expect(!refs.contains { $0.label.hasPrefix("Tasks") })
                return "Notes matched. Tasks unchecked."
            }
            return mode == .parentStatus ? "Open." : "Tasks matched. Notes did not."
        }
    }

    @Test(arguments: Selector.allCases)
    func noHelpersAndNoOtherListsKeepTheRequestedRead(_ mode: Selector) async throws {
        let receiver = ExactReceiver(mode)
        let grants = mode.tables.count == 2 ? "both" : mode.tables[0].rawValue
        let result = try await SubagentFixture.run(mode.question, grants: grants, solo: mode.solo) {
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
            #expect(result.events.allSatisfy { event in
                event.subagents?.allSatisfy { mode.refused && $0.stage != .completed } ?? true
            })
        }
    }

    @Test func onlyASelectionCanExtendOrNarrowScope() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { fixture in
            let (claim, sources, _) = try await SubagentFixture.submit(Self.question, fixture: fixture)
            let state = await fixture.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let basis = try #require(pin.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                return try #require(ops.first(where: ReadConditions.pagedList))
            }
            let phrasing = [Selector.parentStatus.question, Selector.parentPresence.question,
                             "No helpers. Check Tasks and Notes for the exact title Cedar. Report which lists have a match.",
                             "仅查任务里标题为“Cedar”的条目的完成状态。别查笔记。不要启动助手。",
                             Selector.partial.question + " Also include the bodies.",
                             Selector.partial.question.replacingOccurrences(of: "Lake", with: "Lake or Kite"),
                             Selector.parentStatus.question.replacingOccurrences(of: "不要查笔记", with: "不要查任务"),
                             Selector.parentPresence.question + " Do not check Notes.",
                             "只查任务中题为「Pine」的记录的状态。查笔记。",
                             "Does Kite exist in Tasks and Notes?", Self.question,
                             "请两位助手分别核实标题 Kite 在任务和笔记中是否存在。只使用已授权的列表，并说明哪些无法核实。",
                             Self.question + " Also check the rest.", Self.question + " Do not check.",
                             Self.question.replacingOccurrences(of: "in Notes", with: "in Tasks"),
                             Self.question.replacingOccurrences(of: "Kite", with: "Kite or Pine")]
            try #require(lists.count == 2)
            for question in phrasing {
                try ReviewedPair.whole(question)
                var changed = pin
                changed.selection?.sharedSubagentInput = SharedSubagentInput(question)
                let full = ReadConditions(changed)
                #expect(full.permits(lists[0]) && full.permits(lists[1]))
                changed.selection?.approved = [lists[0].binding.id]
                let narrowed = ReadConditions(changed)
                #expect(narrowed.permits(lists[0]) && !narrowed.permits(lists[1]))
                changed.selection?.approved = [UUID()]
                #expect(!ReadConditions(changed).permits(lists[0]) && !ReadConditions(changed).permits(lists[1]))
            }
        }
    }
}
#endif
