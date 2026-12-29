#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Both connectors are approved in every run. Inspect what the subscription
/// actually receives, independent of the richer receipts kept by the host.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentFieldTests {
    enum Scenario: CaseIterable, Sendable {
        case presence, presenceChinese, sameTitle, titles
        case status, missingStatus, staleStatus, broadStatus, wrongSibling
        case assistantPresence, reversedPresence, assistantFields, reversedFields

        var question: String {
            switch self {
            case .assistantPresence: "只用已经选中的任务和笔记。请两位助手分头查标题「Kite」，分别告诉我有没有。"
            case .reversedPresence: "仅使用已勾选的笔记与任务。核对标题为“Lake”，逐一说明是否存在。"
            case .assistantFields:
                "Use two assistants, one per list. For the exact title Kite, give me its status in Tasks and the body of the note in Notes. No other fields."
            case .reversedFields: "For the exact title Kite, return the body in Notes and its status in Tasks. No other fields."
            case .presenceChinese: "任务和笔记里都查一下 Lake，分别告诉我有没有。"
            case .presence, .sameTitle, .wrongSibling:
                "Check Notes and Tasks separately for an entry titled \(title). Tell me which lists have it."
            case .titles: "List every title once."
            default: "Check the task titled \(title) in Tasks, not Pine. What is its status?"
            }
        }

        var title: String {
            switch self {
            case .presence, .presenceChinese, .wrongSibling, .reversedPresence: "Lake"
            case .missingStatus: "Unused"
            default: "Kite"
            }
        }

        var targets: [Flagship.Package] {
            switch self {
            case .reversedPresence, .reversedFields: [.notes, .tasks]
            case .presence, .presenceChinese, .sameTitle, .titles, .wrongSibling,
                 .assistantPresence, .assistantFields: [.tasks, .notes]
            default: [.tasks] // Notes has the same title but no task status.
            }
        }

        var refused: Bool { self == .staleStatus || self == .broadStatus || self == .wrongSibling }
        var readsBody: Bool { self == .assistantFields || self == .reversedFields }
        var exactPair: Bool { readsBody || self == .assistantPresence || self == .reversedPresence }

        func goal(for table: Flagship.Package) -> String {
            switch self {
            case .assistantPresence, .reversedPresence:
                "核实是否有标题与用户所给标题完全相同的\(table == .tasks ? "任务" : "笔记")。"
            case .assistantFields, .reversedFields:
                "Verify the exact title match and return only the \(table == .tasks ? "task status" : "note body")."
            default: "Verify \(table.label)"
            }
        }

        func input(for table: Flagship.Package) -> [String: Any] {
            if exactPair { return ["filter": ["title": title], "limit": 1] }
            if self == .titles { return ["limit": 3] }
            if self == .broadStatus { return ["limit": 2] }
            // A bad second selector must not even start the valid first job.
            var predicate = title
            if self == .staleStatus { predicate = "Pine" }
            if self == .wrongSibling && table == .notes { predicate = "Kite" }
            return ["filter": ["title": predicate], "limit": 2]
        }

        func projection(for table: Flagship.Package) -> String {
            switch self {
            case .titles:
                table == .tasks ? #"{"titles":["Kite","Cedar","Pine"]}"# : #"{"titles":["Kite","Lake","Orchid"]}"#
            case .assistantFields, .reversedFields:
                table == .tasks ? #"{"items":[{"status":"open"}]}"# : #"{"items":[{"body":"Quartz"}]}"#
            case .status: #"{"items":[{"status":"open"}]}"#
            default: table.titles.contains(title) ? #"{"matched":true}"# : #"{"matched":false}"#
            }
        }
    }

    private actor Receiver {
        let mode: Scenario
        var planned = false
        var final = false
        var evidence = [String: ContextBlock]()

        let question: String
        init(_ mode: Scenario, question: String) {
            self.mode = mode
            self.question = question
        }

        private func spawn(_ frame: Flagship.Frame) throws -> String {
            #expect(frame.reads.count == mode.targets.count)
            let jobs = try mode.targets.map { table -> [String: Any] in
                let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                return ["goal": mode.goal(for: table), "handle": offer.handle, "input": mode.input(for: table)]
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
        }

        private func source(_ block: ContextBlock) throws -> Flagship.Package {
            let label = block.label.lowercased().components(separatedBy: " · ").first
            return try #require(mode.targets.first { $0.rawValue == label })
        }

        func respond(_ body: Data) throws -> String {
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(object["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            let refs = frame.blocks.filter { $0.kind == .reference }
            #expect(frame.pages.isEmpty)
            let privateValues = Flagship.Package.allCases.flatMap(\.ids) + ["Drift", "Spruce", "2027-04-0"]
            #expect(!privateValues.contains(where: wire.contains))
            // The raw body embeds JSON inside message strings and quoted reports.
            // A value can only originate in that table's own child response.
            let unescaped = wire.replacingOccurrences(of: "\\", with: "")
            let hasStatus = unescaped.contains(#""open""#)
            let hasBody = wire.contains("Quartz")
            if !mode.readsBody { #expect(!hasBody) }
            if mode.exactPair && !mode.readsBody { #expect(!hasStatus) }
            if mode != .titles {
                // An exact predicate can repeat the literal already in the
                // question. Neither a sibling nor the coordinator gets extra rows.
                for title in Flagship.Package.allCases.flatMap(\.titles) where !question.contains(title) {
                    #expect(!wire.contains(title))
                }
            }
            if !planned {
                planned = true
                try #require(instructions.contains("\"spawn\"") && refs.isEmpty)
                if mode.exactPair { #expect(!hasStatus && !hasBody) }
                return try spawn(frame)
            }
            #expect(frame.offers.isEmpty)
            if instructions.contains("Subagent coordinator") {
                #expect(!mode.refused && refs.isEmpty)
                if mode.readsBody {
                    #expect(hasStatus == wire.contains("TasksChecked"))
                    #expect(hasBody == wire.contains("NotesChecked"))
                }
                return #"{"action":"wait"}"#
            }
            if instructions.contains("Read-only subagent") {
                try #require(!mode.refused && refs.count == 1)
                let ref = try #require(refs.first)
                let table = try source(ref)
                #expect(frame.blocks.allSatisfy { $0.kind == .reference || $0.kind == .progress })
                #expect(wire.contains(mode.goal(for: table)))
                #expect(wire.contains("exactTitleFilter") == (mode != .titles))
                #expect(instructions.contains("Host verification:") == (mode != .titles))
                if mode.exactPair {
                    #expect(wire.contains(mode.title))
                    #expect(hasStatus == (mode.readsBody && table == .tasks))
                    #expect(hasBody == (mode.readsBody && table == .notes))
                }
                #expect(!instructions.contains(#"{"read":"next"}"#))
                #expect(ref.text == mode.projection(for: table))
                #expect(evidence[table.rawValue] == nil)
                evidence[table.rawValue] = ref
                let other: Flagship.Package = table == .tasks ? .notes : .tasks
                #expect(!wire.contains(mode.goal(for: other)) && !wire.contains("\(other.label)Checked"))
                if mode == .titles {
                    for title in other.titles.dropFirst() { #expect(!wire.contains(title)) }
                }
                let reply: [String: Any] = ["report": "\(table.label)Checked", "quotes": [ref.text]]
                return String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
            }

            try #require(!final)
            final = true
            if mode.refused {
                #expect(refs.isEmpty && evidence.isEmpty)
                return "No verified result."
            }
            try #require(refs.count == mode.targets.count && evidence.count == refs.count)
            #expect(Set(refs.map(\.citation)).count == refs.count)
            if mode.readsBody { #expect(hasStatus && hasBody) }
            // Derive the answer from the original references, even when
            // two sources returned identical booleans in a different order.
            var answer = [String]()
            for table in mode.targets {
                let original = try #require(evidence[table.rawValue])
                let ref = try #require(refs.first { $0.citation == original.citation })
                #expect(original == ref)
                #expect(wire.contains("\(table.label)Checked"))
                let value = try #require(JSONSerialization.jsonObject(with: Data(ref.text.utf8)) as? [String: Any])
                if let titles = value["titles"] as? [String] {
                    for title in titles where !answer.contains(title) { answer.append(title) }
                } else if let items = value["items"] as? [[String: String]] {
                    answer.append(try #require(items.first?[table == .tasks ? "status" : "body"]))
                } else {
                    let matched = try #require(value["matched"] as? Bool)
                    answer.append(table.label + (matched ? " yes" : " no"))
                }
            }
            return answer.joined(separator: ", ")
        }
    }

    @Test(arguments: Scenario.allCases)
    func projectEachDelegatedReadBeforeSending(_ mode: Scenario) async throws {
        try await exercise(mode, question: mode.question)
    }

    @Test(arguments: [Scenario.status, .staleStatus, .broadStatus], [
        "What is the status of the Kite task?",
        "在任务里查「Kite」。只告诉我它的状态。"
    ])
    func sameFieldWhenTheReadIsDelegated(_ mode: Scenario, _ question: String) async throws {
        try await exercise(mode, question: question)
    }

    private func exercise(_ mode: Scenario, question: String) async throws {
        let receiver = Receiver(mode, question: question)
        let result = try await SubagentFixture.run(question, grants: "both") {
            try await receiver.respond($0)
        }
        #expect(await receiver.planned)
        #expect(await receiver.final)
        #expect(result.status == .completed)
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        let jobs = result.events.last?.subagents ?? []
        let dispatched = result.calls.compactMap { $0.subagent?.id }
        if mode.refused {
            #expect(result.receipts.isEmpty && jobs.isEmpty)
            #expect(result.calls.allSatisfy { $0.subagent == nil })
            #expect(result.answer == "No verified result.")
            return
        }
        let expected = mode.targets.map(\.rawValue)
        #expect(result.receipts.map(\.package).sorted() == expected.sorted())
        #expect(jobs.map { $0.source.rawValue } == expected)
        #expect(jobs.allSatisfy { !$0.local && $0.stage == .completed })
        #expect(dispatched.count == jobs.count && Set(dispatched) == Set(jobs.map(\.id)))
        let answer: String = switch mode {
        case .titles: "Kite, Cedar, Pine, Lake, Orchid"
        case .status: "open"
        case .missingStatus: "Tasks no"
        case .sameTitle, .assistantPresence: "Tasks yes, Notes yes"
        case .reversedPresence: "Notes yes, Tasks no"
        case .assistantFields: "open, Quartz"
        case .reversedFields: "Quartz, open"
        default: "Tasks no, Notes yes"
        }
        #expect(result.answer == answer)
    }
}
#endif
