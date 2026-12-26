import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CardEmailSelectionTests {
    private func row(_ index: Int, _ label: String, _ value: String) -> CJ {
        .object(["index": .int(index), "label": .string(label), "value": .string(value)])
    }

    @Test func exactRowOnBothReads() throws {
        let home = row(1, "Home", "one@example.test")
        let work = row(2, "Café", "two@example.test")
        let selection = try CardEmailSelection(result: .object(["items": .array([home, work])]))
        #expect(try selection.check(work) == "two@example.test")
        for invalid in [row(0, "Café", "two@example.test"), row(1, "Café", "two@example.test"),
                        row(3, "Café", "two@example.test"), row(2, "Cafe\u{301}", "two@example.test"),
                        row(2, "Café", "one@example.test"), row(2, "Café", "TWO@example.test")] {
            #expect(throws: (any Error).self) { try selection.check(invalid) }
        }
        for items in [[], [home], [work, home], [home, home], [home, row(2, "Other", "two@example.test")]] {
            #expect(throws: (any Error).self) {
                try CardEmailSelection(result: .object(["items": .array(items)])).check(work)
            }
        }
    }

    @Test func noHeaderOrExtraRecipient() throws {
        for value in ["", "one@example.test,two@example.test", "one@example.test\nBcc:two@example.test"] {
            let item = row(1, "Work", value)
            let selected = try CardEmailSelection(result: .object(["items": .array([item])]))
            #expect(throws: (any Error).self) { try selected.check(item) }
        }
        var fields = Dictionary(uniqueKeysWithValues: MailCompose.keys.union(["local", "revision"]).map { ($0, CJ.string("")) })
        fields["to"] = .string("one@example.test")
        let pin = try TaskBasis.fingerprint("one@example.test")
        try CardEmailSelection.checkDraft(.object(fields), recipient: pin)
        for key in ["to", "cc", "bcc", "replyTo", "from", "attachments", "source", "sourceTitle", "local", "revision", "extra"] {
            let altered = fields.merging([key: .string("two@example.test")]) { $1 }
            #expect(throws: (any Error).self) {
                try CardEmailSelection.checkDraft(.object(altered), recipient: pin)
            }
        }
    }
}
