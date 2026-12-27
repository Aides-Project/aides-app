import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolWindowTests {
    @Test func referencesCannotReadOtherFilesOrPatchOutsideTheCurrentFragment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let content = "\u{feff}" + String(repeating: "漢💡", count: 10_000) + "\r\nold text\r\nlast"
        try Data(content.utf8).write(to: f.folder.appending(path: "daily.md"))
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Edit daily.md")
        let offer = try await tool.gateway.projectToolOffer(claim: tool.claim, model: f.model, store: f.service.store)
        let current = await f.service.store.snapshot()
        let intent = try #require(current.context.requests[tool.claim.run.id]?.editIntent)
        let file = try #require(offer.files.first)
        let initial = ProjectToolWindow(width: 256, offsets: [:])
        let nonce = offer.nonce
        for request in [
            #"{"offer":"stale","read":[{"ref":"F1","find":"last"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F2","find":"old"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"-1"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"70020"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"7","path":"other.md"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"7"}],"edits":[]}"#
        ] {
            #expect(throws: ProjectToolProposal.Invalid.self) { try initial.request(request, offer: offer) }
        }
        let read = #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"69999"}]}"#
        let offsets = try #require(try initial.request(read, offer: offer))
        let tail = ProjectToolWindow(width: 256, offsets: offsets)
        for window in [initial, tail] {
            let excerpt = try #require(try window.excerpt(file))
            #expect(Data(content.utf8)[excerpt.range] == Data(excerpt.text.utf8))
        }
        let proposal = #"{"offer":"\#(nonce)","edits":[{"ref":"F1","op":"modify","old":"old text\nlast","new":"new text\nlast"}]}"#
        func commands(_ window: ProjectToolWindow) throws -> [ProjectToolEdit] {
            try offer.commands(from: proposal, run: tool.claim.run.id, intent: intent, grant: tool.grant,
                               limitedTo: nil, window: window)
        }
        #expect(throws: ProjectToolProposal.Invalid.self) { try commands(initial) }
        let candidate = try #require(try commands(tail).first?.input.text)
        let expected = content.replacingOccurrences(of: "old text", with: "new text")
        #expect(candidate.utf8.elementsEqual(expected.utf8))
        let duplicate = ProjectToolProposal(reference: "F1", kind: .modify, destination: nil, old: "漢💡", new: "ok")
        #expect(throws: ProjectToolProposal.Invalid.self) {
            try duplicate.candidate(original: content, visible: 3..<10)
        }
    }
}
