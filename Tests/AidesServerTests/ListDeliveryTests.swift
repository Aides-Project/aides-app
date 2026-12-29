#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ListDeliveryTests {
    enum Example: CaseIterable, Sendable {
        case key, record, field, presence
        var question: String {
            switch self {
            case .key: "In Tasks, find T42 and tell me its title."
            case .record: "Workshop 里有篇 Aides Notes 笔记叫「Kite」。请只打开这篇，把正文原样抄给我。"
            case .field: "在 Workshop 的 Aides Tasks 里查标题为「Kite」的任务，告诉我优先级。"
            case .presence: "Check whether the exact title Kite appears in both Tasks and Notes. No helpers."
            }
        }
        var owners: [Flagship.Package] {
            switch self {
            case .key, .field: [.tasks]
            case .record: [.notes]
            case .presence: [.tasks,.notes]
            }
        }
        var projection: String {
            switch self {
            case .key: #"{"items":[{"title":"Cedar"}]}"#
            case .record: #"{"items":[{"body":"Quartz"}]}"#
            case .field: #"{"items":[{"priority":"high"}]}"#
            case .presence: #"{"matched":true}"#
            }
        }
    }

    private actor Receiver {
        let sample: Example
        let direct: Bool
        var planned = false
        var child: ContextBlock?
        init(_ sample: Example, direct: Bool) {
            self.sample = sample
            self.direct = direct
        }
        func respond(_ bytes: Data) throws -> String {
            var http = URLRequest(url: URL(fileURLWithPath:"/"))
            http.httpBody = bytes
            let frame = try Flagship.Frame(http)
            let data = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
            let rules = try #require(data["instructions"] as? String)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let wire = String(decoding:bytes, as:UTF8.self).replacingOccurrences(of:"\\",with:"")
            #expect(!["T17","N17","T93","N93","2027-04-", "Drift", "Spruce",
                       #""tags":"blue""#, #""status":"open""#, #""status":"done""#].contains(where:wire.contains))
            #expect(frame.pages.isEmpty)
            if sample == .presence { #expect(!rules.contains(#""spawn""#)) }
            if !planned {
                try #require(refs.isEmpty && frame.reads.count == sample.owners.count)
                planned = true
                let jobs = try sample.owners.map { table -> [String:Any] in
                    let op = try #require(frame.reads.first { $0.name.contains(table.label) })
                    let input: [String:Any] = sample == .key ? ["ids":["T42"]] : ["filter":["title":"Kite"]]
                    return ["handle":op.handle, "input":input, direct ? "op" : "goal":direct ? "read_operation" : "Verify the requested field"]
                }
                return String(decoding:try JSONSerialization.data(withJSONObject:[direct ? "requests" : "spawn":jobs]),as:UTF8.self)
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if rules.contains("Next step only.") {
                #expect(refs.isEmpty)
                return #"{"action":"answer"}"#
            }
            try #require(refs.count == sample.owners.count)
            for owner in sample.owners {
                let ref = try #require(refs.first { $0.label.hasPrefix(owner.label) })
                #expect(ref.text == sample.projection)
            }
            if rules.contains("Read-only subagent") {
                try #require(!direct && refs.count == 1)
                child = refs[0]
                let report: [String:Any] = ["report":"Verified","quotes":[refs[0].text]]
                return String(decoding:try JSONSerialization.data(withJSONObject:report),as:UTF8.self)
            }
            if !direct { #expect(refs.first == child) }
            return "Reviewed."
        }
    }

    @Test(arguments: Example.allCases, [false,true])
    func parentAndChildUseOneSelection(_ example: Example, solo: Bool) async throws {
        let direct = solo || example == .presence
        let receiver = Receiver(example,direct:direct)
        let result = try await SubagentFixture.run(example.question,solo:solo) {
            try await receiver.respond($0)
        }
        #expect(await receiver.planned)
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.receipts.map(\.package).sorted() == example.owners.map(\.rawValue).sorted())
        #expect(result.calls.contains { $0.subagent != nil } == !direct)
    }
}
#endif
