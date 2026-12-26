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
}
