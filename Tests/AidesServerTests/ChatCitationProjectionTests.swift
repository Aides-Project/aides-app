import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatCitationProjectionTests {
    @Test(arguments: [false, true])
    func onlyHostSentencesGetLinksAndEachReadRechecksThePin(legacy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let prompts = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: files.appending(path: "requests.json")))
        var fixture = try await MixedReplySourceTests.Fixture(root, question: try #require(prompts["en"]),
            csv: try String(contentsOf: files.appending(path: "week.csv"), encoding: .utf8),
            note: try String(contentsOf: files.appending(path: "notes.md"), encoding: .utf8), forecast: true)
        let offer = try #require(fixture.plan.presentationOffer)
        let table = try #require(fixture.plan.trace.sources.first { $0.location.id == fixture.source.first.id })
        let source = try #require(fixture.plan.trace.sources.first { $0.location.id == fixture.other.id })
        let message = try fixture.complete(offer.header + "\n" + #"""
        {"summary":"Reading report","blocks":[
          {"kind":"weeklyReport","source":"\#(table.id)","fallback":"Report"},
          {"kind":"table","source":"\#(table.id)","fallback":"Rows"},
          {"kind":"markdown","text":"Fabricated [R999](https://example.test)"},
          {"kind":"code","text":"print(999)"},
          {"kind":"math","text":"999"}]}
        """#)
        let gateway = OperationGateway(registry: fixture.source.registry)
        let device = fixture.request.deviceID
        let task = message.id
        func index(_ state: ServerState) throws -> ChatCitationTrace {
            let trace = try gateway.trace(task, device: device, in: state)
            return ChatProjection.$enabled.withValue(true) {
                state.citationTrace(trace, task: task, device: device)
            }
        }
        let current = try index(fixture.state)
        let key = source.id
        let summary = table.id
        let actual = try #require(message.presentation?.blocks)
        let generated = actual.filter { $0.id.hasPrefix("b") }
        #expect(Set(generated.map(\.kind)) == ["markdown", "math", "code"])
        #expect(generated.allSatisfy { current.displayPins?[$0.id] == nil })
        #expect(actual.first?.text?.contains("280") == true)
        #expect(Array(current.anchors.values) == [summary])
        #expect(current.anchors.keys.first?.hasSuffix(":summary") == true)
        let text = try gateway.citation(task, key: key, device: device, in: fixture.state)
        #expect(text.contains("海雾散了"))
        if legacy {
            // Replay the old host's saved block format separately. Only the
            // fitted, completed turn supplies identities and the original quote.
            let turn = try #require(fixture.request.turnIdentity)
            let csv = ChatSourceIdentity(turn: turn, key: summary, location: table.location)
            let note = ChatSourceIdentity(turn: turn, key: key, location: source.location)
            let quote = try #require(text.split(whereSeparator: \.isNewline).first { $0.contains("海雾散了") })
            var saved = actual.filter { !$0.id.hasPrefix("b") }
            saved.append(try #require(note.pin(.init(id: "excerpt", kind: "markdown", fallback: String(quote), text: String(quote)))))
            saved.append(try #require(csv.pin(.init(id: "formula", kind: "math", fallback: "280/7", text: "280/7"))))
            saved.append(try #require(csv.pin(.init(id: "example", kind: "code", fallback: "sum", text: "sum(minutes)"))))
            var old = message
            old.presentation = .init(blocks: saved)
            let i = try #require(fixture.state.app.chats[0].messages.firstIndex { $0.id == task })
            fixture.state.app.chats[0].messages[i] = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(old))
        }
        let active = try index(fixture.state)
        let reply = try #require(fixture.state.app.chats[0].messages.first { $0.id == task })
        let blocks = try #require(reply.presentation?.blocks).filter { $0.id.hasPrefix("src1:") }
        let pins = try #require(active.displayPins)
        #expect(Set(pins.keys) == Set(blocks.map(\.id)))
        #expect(Set(pins.values) == [summary, key])
        let kinds: Set<String> = legacy ? ["code", "math", "markdown", "table", "citation"] : ["markdown", "table", "citation"]
        #expect(Set(blocks.map(\.kind)) == kinds)
        #expect(active.anchors.count == (legacy ? 2 : 1))
        #expect(active.anchors.first { $0.key.hasSuffix(":excerpt") }?.value == (legacy ? key : nil))
        #expect(active.anchors.first { $0.key.hasSuffix(":summary") }?.value == summary)
        let decoded = try JSONDecoder().decode(ChatCitationTrace.self, from: JSONEncoder().encode(active))
        #expect(decoded.displayPins == pins)
        #expect(active.trace.sources.first { $0.id == key }?.location.id == fixture.other.id)
        #expect(active.trace.sources.first { $0.id == summary }?.location.id == fixture.source.first.id)
        #expect(try gateway.citation(task, key: key, device: device, in: fixture.state) == text)
        let evidence = try fixture.state.sourcePanel(task: task, key: key, device: device, text: text)
        #expect(evidence.source?.location == source.location)
        #expect(evidence.text == text)
        var changed = fixture.state
        changed.context.traces[task]?.sources.append(source)
        let duplicate = try index(changed)
        #expect(!duplicate.anchors.values.contains(key) && duplicate.displayPins?.values.contains(key) == false)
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
        #expect(Array(lostTable.anchors.values) == (legacy ? [key] : []))
        #expect(try gateway.citation(task, key: key, device: device, in: changed) == text)
        #expect(throws: StorageError.self) { try gateway.citation(task, key: summary, device: device, in: changed) }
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
