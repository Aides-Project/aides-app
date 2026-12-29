import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatCitationProjectionTests {
    @Test func onlyHostSentencesGetLinksAndEachReadRechecksThePin() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let prompts = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: files.appending(path: "requests.json")))
        var fixture = try await MixedReplySourceTests.Fixture(root, question: try #require(prompts["en"]),
            csv: try String(contentsOf: files.appending(path: "week.csv"), encoding: .utf8),
            note: try String(contentsOf: files.appending(path: "notes.md"), encoding: .utf8), forecast: true)
        let message = try fixture.complete("Fabricated [R999](https://example.test)")
        let gateway = OperationGateway(registry: fixture.source.registry)
        let device = fixture.request.deviceID
        let task = message.id
        func index(_ state: ServerState) throws -> ChatCitationTrace {
            let trace = try gateway.trace(task, device: device, in: state)
            return ChatProjection.$enabled.withValue(true) {
                state.citationTrace(trace, task: task, device: device)
            }
        }
        let active = try index(fixture.state)
        #expect(active.anchors.count == 2)
        let blocks = try #require(message.presentation?.blocks).filter { $0.id.hasPrefix("src1:") }
        let pins = try #require(active.displayPins)
        #expect(Set(pins.keys) == Set(blocks.map(\.id)))
        #expect(Set(blocks.map(\.kind)).isSuperset(of: ["code", "math", "markdown", "table"]))
        let decoded = try JSONDecoder().decode(ChatCitationTrace.self, from: JSONEncoder().encode(active))
        #expect(decoded.displayPins == pins)
        let key = try #require(active.anchors.first { $0.key.hasSuffix(":excerpt") }?.value)
        let source = try #require(active.trace.sources.first { $0.id == key })
        #expect(source.location.id == fixture.other.id)
        let summary = try #require(active.anchors.first { $0.key.hasSuffix(":summary") }?.value)
        #expect(active.trace.sources.first { $0.id == summary }?.location.id == fixture.source.first.id)
        let text = try gateway.citation(task, key: key, device: device, in: fixture.state)
        #expect(text.contains("海雾散了"))
        let evidence = try fixture.state.sourcePanel(task: task, key: key, device: device, text: text)
        #expect(evidence.source?.location == source.location)
        #expect(evidence.text == text)
        var changed = fixture.state
        changed.context.traces[task]?.sources.append(source)
        #expect(try index(changed).anchors.values.contains(key) == false)
        #expect(throws: StorageError.self) { try gateway.citation(task, key: key, device: device, in: changed) }
        changed = fixture.state
        changed.context.requests[task]?.attemptID = UUID()
        #expect(try index(changed).anchors.isEmpty)
        #expect(try index(changed).displayPins?.isEmpty == true)
        #expect(throws: StorageError.self) { try gateway.citation(task, key: key, device: device, in: changed) }
        changed = fixture.state
        changed.documents?.removeAll { $0.id == fixture.other.id }
        let revoked = try index(changed)
        #expect(Array(revoked.anchors.values) == [summary])
        #expect(revoked.displayPins == pins.filter { $0.value != key })
        #expect(!revoked.trace.sources.contains { $0.id == key })
        #expect(throws: StorageError.self) { try gateway.citation(task, key: key, device: device, in: changed) }
        changed = fixture.state
        changed.documents?.removeAll { $0.id == fixture.source.first.id }
        let lostTable = try index(changed)
        #expect(lostTable.displayPins == pins.filter { $0.value != summary })
        #expect(Array(lostTable.anchors.values) == [key])
    }

    @Test func oldHostsAndModelAssertionsSupplyNoSentenceLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try await MixedReplySourceTests.Fixture(root, question: "Cite the notes.")
        let raw = "An assertion [R1](https://example.test/R1)."
        let message = try fixture.complete(raw)
        #expect(message.text == raw)
        let device = fixture.request.deviceID
        let trace = try OperationGateway(registry: fixture.source.registry)
            .trace(message.id, device: device, in: fixture.state)
        let live = ChatProjection.$enabled.withValue(true) {
            fixture.state.citationTrace(trace, task: message.id, device: device)
        }
        #expect(live.anchors.isEmpty)
        let old = try JSONDecoder().decode(ChatCitationTrace.self, from: JSONEncoder().encode(trace))
        #expect(old.anchors.isEmpty)
        #expect(old.displayPins == nil)
        #expect(old.trace.sources.map(\.id) == trace.sources.map(\.id))
    }
}
