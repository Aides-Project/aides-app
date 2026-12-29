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

        var question: String {
            switch self {
            case .presenceChinese: "任务和笔记里都查一下 Lake，分别告诉我有没有。"
            case .presence, .sameTitle, .wrongSibling:
                "Check Notes and Tasks separately for an entry titled \(title). Tell me which lists have it."
            case .titles: "List every title once."
            default: "Check the task titled \(title) in Tasks, not Pine. What is its status?"
            }
        }

        var title: String {
            switch self {
            case .presence, .presenceChinese, .wrongSibling: "Lake"
            case .missingStatus: "Unused"
            default: "Kite"
            }
        }

        var targets: [Flagship.Package] {
            switch self {
            case .presence, .presenceChinese, .sameTitle, .titles, .wrongSibling: [.tasks, .notes]
            default: [.tasks] // Notes has the same title but no task status.
            }
        }

        var refused: Bool { self == .staleStatus || self == .broadStatus || self == .wrongSibling }

        func input(for table: Flagship.Package) -> [String: Any] {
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

        init(_ mode: Scenario) { self.mode = mode }

        private func spawn(_ frame: Flagship.Frame) throws -> String {
            #expect(frame.reads.count == mode.targets.count)
            let jobs = try mode.targets.map { table -> [String: Any] in
                let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                return ["goal": "Verify \(table.label)", "handle": offer.handle, "input": mode.input(for: table)]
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
            let privateValues = Flagship.Package.allCases.flatMap(\.ids) + ["Quartz", "Drift", "Spruce", "2027-04-0"]
            #expect(!privateValues.contains(where: wire.contains))
            if mode != .titles {
                // An exact predicate can repeat the literal already in the
                // question. Neither a sibling nor the coordinator gets extra rows.
                for title in Flagship.Package.allCases.flatMap(\.titles) where !mode.question.contains(title) {
                    #expect(!wire.contains(title))
                }
            }
            if !planned {
                planned = true
                try #require(instructions.contains("\"spawn\"") && refs.isEmpty)
                return try spawn(frame)
            }
            #expect(frame.offers.isEmpty)
            if instructions.contains("Subagent coordinator") {
                #expect(!mode.refused && refs.isEmpty)
                return #"{"action":"wait"}"#
            }
            if instructions.contains("Read-only subagent") {
                try #require(!mode.refused && refs.count == 1)
                let ref = try #require(refs.first)
                let table = try source(ref)
                #expect(frame.blocks.allSatisfy { $0.kind == .reference || $0.kind == .progress })
                #expect(wire.contains("Verify \(table.label)"))
                #expect(!instructions.contains(#"{"read":"next"}"#))
                #expect(ref.text == mode.projection(for: table))
                #expect(evidence[table.rawValue] == nil)
                evidence[table.rawValue] = ref
                let other: Flagship.Package = table == .tasks ? .notes : .tasks
                #expect(!wire.contains("Verify \(other.label)") && !wire.contains("\(other.label)Checked"))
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
                    answer.append(try #require(items.first?["status"]))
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
        let receiver = Receiver(mode)
        let result = try await SubagentFixture.run(mode.question, grants: "both") {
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
        case .sameTitle: "Tasks yes, Notes yes"
        default: "Tasks no, Notes yes"
        }
        #expect(result.answer == answer)
    }
}
#endif
