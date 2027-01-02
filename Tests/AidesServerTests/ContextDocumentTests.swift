import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ContextDocumentTests {
    @Test func receiptIsReconstructedAndRecheckedForEitherReader() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Ferry ticket ABC9", answer: "On the desk")
        let next = try await chat.reply("What was the number?", peer: true, answer: "ABC9")
        let task = next.claim.run.id
        let service = try await AidesService(host: f.service.host)
        var state = await service.store.snapshot()
        let calls = try state.contextDocumentCalls(for: task, device: f.owner)
        try #require(calls.count == 1)
        let view = try state.contextDocument(for: task, device: f.owner)
        #expect(view.callID == calls.first)
        #expect(view.sections.first { $0.detail == .runtime }?.text == "reply")
        #expect(try state.contextDocument(for: task, device: f.owner, call: calls.first).revision == view.revision)
        let expected = ["Ferry ticket ABC9", "On the desk", "What was the number?"]
        for device in [f.owner, f.peer] {
            let sections = try state.contextDocument(for: task, device: device).sections
            #expect(sections.filter { $0.loaded && $0.detail == nil }.compactMap(\.text) == expected)
        }
        let receipt = try AppJSON.encoder().encode(state.context.calls[view.callID])
        #expect(!String(decoding: receipt, as: UTF8.self).contains("ABC9"))
        #expect(throws: (any Error).self) { try state.contextDocument(for: task, device: UUID()) }
        #expect(throws: (any Error).self) { try state.contextDocument(for: task, device: f.owner, call: UUID()) }
        try state.removeFixtureExchange(containing: first.claim.origin)
        let redacted = try state.contextDocument(for: task, device: f.owner)
        #expect(redacted.revision != view.revision)
        #expect(redacted.sections.filter { $0.detail == nil }.compactMap(\.text) == ["What was the number?"])
        try state.removeFixtureExchange(containing: next.claim.origin)
        #expect(throws: (any Error).self) { try state.contextDocument(for: task, device: f.owner) }
    }
}
