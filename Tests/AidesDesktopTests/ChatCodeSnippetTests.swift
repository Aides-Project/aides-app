import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatCodeSnippetTests {
    @Test func structuredCodeRequiresInlineTextAndPassiveMetadata() {
        func read(_ payload: ComponentJSON?, kind: String = "code", artifact: ArtifactRef? = nil) -> ChatCodeSyntax? {
            let block = MessageBlock(id: "a", kind: kind, fallback: "Example", text: "+ text",
                                     payload: payload, artifact: artifact)
            return ChatCodeSnippet(block)?.syntax
        }
        #expect(read(nil) == .plain)
        #expect(read(.object(["language": .string("diff")])) == .diff)
        #expect(read(.object(["language": .string("C++")])) == .plain)
        #expect(read(.object(["language": .string("Swift")])) == .swift)
        #expect(read(.object(["language": .string("../path")])) == nil)
        #expect(read(.object(["language": .string("swift"), "run": .bool(true)])) == nil)
        #expect(read(nil, kind: "diff") == nil)
        #expect(read(nil, artifact: ArtifactRef(id: UUID(), revision: 1)) == nil)
    }

    @Test func explicitLocalExportPreservesBytesAndCannotReplaceAFile() throws {
        let source = "\tprint(\"e\u{301}中文\")\r\n    x = 1 \r\n"
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
        try ChatCodeSnippet.save(source, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: (any Error).self) { try ChatCodeSnippet.save("replacement", to: url) }
        #expect(throws: (any Error).self) { try ChatCodeSnippet.save(source, to: URL(string: "https://example.org/")!) }
        #expect(try Data(contentsOf: url) == Data(source.utf8))
    }

    @Test func wrappedLongLinesUseABoundedViewportWithoutModifyingTheSource() {
        let metrics = ChatReadingMetrics(bodySize: 28, codeSize: 13)
        let viewport = ChatCodeViewport(source: String(repeating: "a", count: 4096), metrics: metrics)
        #expect(viewport.initial == ceil(metrics.codeLineHeight))
        #expect(viewport.height(measured: 74.1) == 75)
        #expect(viewport.height(measured: 2600) == viewport.limit)
        #expect(viewport.height(measured: .infinity) == viewport.initial)
        let multiline = ChatCodeViewport(source: "x\r\n\t1\r\n", metrics: metrics)
        #expect(multiline.initial == ceil(metrics.codeLineHeight * 3))
    }

    @Test func copyRejectsHiddenCodeAndRetainsAllowedSourceBytes() {
        let source = "\tlet cafe = \"e\u{301}\"  \r\n\r\n"
        let blocks: [MessageBlock] = [
            .init(id: "1", kind: "code", fallback: "Hidden", text: "secret",
                  payload: .object(["run": .bool(true)])),
            .init(id: "2", kind: "code", fallback: "Code", text: source)
        ]
        let reply = Message("Summary", role: .assistant, presentation: .init(blocks: blocks))
        let expected = ChatPresentationMode.enabled ? "Hidden\n\n" + source : "Summary"
        #expect(ChatReplyCopy.text(for: reply).utf8.elementsEqual(expected.utf8))
    }
}
