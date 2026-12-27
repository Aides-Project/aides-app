import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatCitationTests {
    private func marker(_ key: String) -> MessageBlock {
        MessageBlock(id: "internal-marker", kind: "citation", fallback: "View source",
                     payload: .object(["key": .string(key)]))
    }

    @Test func onlyCanonicalHostReferencesBecomeSourceButtons() {
        #expect(ChatCitation(marker("R23"))?.key == "R23")
        for key in ["R0", "R01", "R", "R1/other", "R2\n", "R１２", "R12345678", "https://link.test"] {
            #expect(ChatCitation(marker(key)) == nil)
        }
        #expect(ChatCitation(.init(id: "x", kind: "markdown", fallback: "[R1](https://link.test)",
                                  payload: marker("R1").payload)) == nil)
        #expect(ChatCitation(.init(id: "x", kind: "citation", fallback: "Link", payload: .object([
            "key": .string("R1"), "url": .string("https://link.test")
        ]))) == nil)
        #expect(ChatCitation(.init(id: "x", kind: "citation", fallback: "Link", text: "Fake",
                                  payload: marker("R1").payload)) == nil)
    }

    @Test func resolutionRequiresOneMatchingAuthorizedSourceInThisTrace() {
        var trace = ContextTrace()
        let row = ContextCitation(id: "R1", kind: .reference, location: .init(UUID()), label: "Actual")
        trace.sources = [row]
        #expect(ChatCitation.resolve("R1", in: trace, referenceOnly: true)?.location == row.location)
        #expect(ChatCitation.resolve("R2", in: trace, referenceOnly: true) == nil)
        trace.sources.append(row)
        #expect(ChatCitation.resolve("R1", in: trace, referenceOnly: true) == nil)
        trace.sources = [.init(id: "R1", kind: .history, location: row.location, label: "History")]
        #expect(ChatCitation.resolve("R1", in: trace, referenceOnly: true) == nil)
        #expect(ChatCitation.resolve("R1", in: trace, referenceOnly: false)?.label == "History")
        trace.sources.removeAll()
        #expect(ChatCitation.resolve("R1", in: trace, referenceOnly: false) == nil)
    }

    @Test func documentPositionsAreReadableAndDoNotLeakOpaqueLocations() {
        func title(_ position: String, _ label: String = "Sample", chinese: Bool = false) -> String {
            let row = ContextCitation(id: "R2", kind: .reference, location: .init(UUID(), position: position), label: label)
            return ChatCitation.caption(row, chinese: chinese)
        }
        #expect(title("p. 9 L7–12 · 5", "Sample · p. 9 L7–12 · 5") == "Sample\np. 9, L7–12")
        #expect(title("p. 9 L7–12 · 5", chinese: true) == "Sample\n第 9 页第 7–12 行")
        #expect(title("L1–1 · 1") == "Sample\nL1")
        #expect(title("records:sum:2:7") == "Sample\nColumn 3")
        #expect(title("records:count:2:all", chinese: true) == "Sample\n第 3 列")
        #expect(title("L1–1 · 1", "Sample · Original") == "Sample · Original\nL1")
        #expect(title("operation/path/1/internal") == "Sample")
        #expect(title("other", "spoof\u{202e}title") == "Source")
    }

    @Test func copyFollowsReadingOrderAndNeverMaterializesLiveResults() {
        let table: ComponentJSON = .object([
            "columns": .array([.string("Item"), .string("Value")]),
            "rows": .array([.array([.string("=SUM(A1)"), .number(-2)])]), "totalRows": .number(9)
        ])
        let blocks: [MessageBlock] = [
            .init(id: "a", kind: "markdown", fallback: "alternate", text: "One"),
            marker("R23"),
            .init(id: "b", kind: "code", fallback: "code", text: "    x = 1\n\tprint(x)"),
            .init(id: "c", kind: "table", fallback: "table", payload: table),
            .init(id: "d", kind: "chart", fallback: "Rise", text: "HIDDEN", artifact: .init(id: UUID(), revision: 1)),
            .init(id: "e", kind: "unknown", fallback: "Unknown", text: "HIDDEN"),
            .componentChat(UUID())
        ]
        let reply = Message("Old summary", role: .assistant, presentation: .init(blocks: blocks))
        let copy = ChatReplyCopy.text(for: reply)
        #expect(copy == "One\n\n    x = 1\n\tprint(x)\n\nItem\tValue\n'=SUM(A1)\t-2\n… (1/9)\n\nRise\n\nUnknown\n\nComponent result")
        #expect(ChatReplyCopy.text(for: Message("Old reply", role: .assistant)) == "Old reply")
        #expect(ChatReplyCopy.text(for: reply.displaying("Expired", until: .distantPast)) == "Old summary")
        #expect(ChatReplyCopy.text(for: reply.displaying("Ephemeral", until: .distantFuture)) == "Ephemeral")
    }
}
