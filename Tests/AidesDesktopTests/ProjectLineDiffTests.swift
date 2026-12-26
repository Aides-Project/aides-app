import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectLineDiffTests {
    @Test func offsetsAreRelativeToTheWholeFile() {
        let lines = (1...20).map { "\($0)\n" }
        let before = lines.joined()
        let after = lines.prefix(9).joined() + "a\nb\n" + lines.dropFirst(10).joined()
        let diff = ProjectLineDiff(before: before, after: after)
        #expect(diff.contextIndices() == Array(6...14))
        #expect(diff.added == 2)
        #expect(diff.removed == 1)
        #expect(diff.rows[9].old == 10 && diff.rows[9].new == nil)
        #expect(diff.rows[10].old == nil && diff.rows[10].new == 10)
        #expect(diff.rows.last?.old == 20 && diff.rows.last?.new == 21)
    }

    @Test func bytesControlThePreview() {
        let diff = ProjectLineDiff(before: "a\r\nb\r\u{e9}\n", after: "a\nb\re\u{301}")
        #expect(diff.removed == 2 && diff.added == 2)
        #expect(diff.rows.map(\.ending) == ["CRLF", "LF", "CR", "LF", ""])
        #expect(diff.copyText(from: "a.txt", to: "b.txt").contains("\\ No newline"))
        #expect(ProjectLineDiff(before: nil, after: "").rows.isEmpty)
        #expect(ProjectLineDiff(before: "x", after: nil).removed == 1)
        #expect(ProjectLineDiff(before: nil, after: "\n").added == 1)
        #expect(ProjectLineDiff.visible("\u{202E}a\u{1b}").contains("\\u{202e}a\\u{1b}"))
    }

    @Test func boundedCompleteReplacement() {
        let diff = ProjectLineDiff(before: String(repeating: "a\n", count: 4096),
                                   after: String(repeating: "b\n", count: 4100))
        #expect(diff.replacedRange && diff.added == 4100 && diff.removed == 4096)
        #expect(diff.contextIndices().count == diff.rows.count)
    }

    @Test func independentChoicesAreOrderedAndExpire() throws {
        let items = [ProjectEditStatus.pending, .unavailable, .pending, .pending].map { status in
            ProjectEditItem(id: UUID(), kind: .create, name: "a.txt", destination: nil,
                            before: nil, after: "a", beforeDigest: nil, afterDigest: nil,
                            beforeBytes: 0, afterBytes: 1, status: status)
        }
        let now = Date.now
        var plan = ProjectEditPlan(id: UUID(), run: UUID(), project: UUID(), device: UUID(), undoOf: nil,
                                   expires: now.addingTimeInterval(5), recoveryExpires: now.addingTimeInterval(60),
                                   sequence: 1, fingerprint: "seal", items: items)
        var selection = ProjectEditSelection()
        #expect(selection.decision(for: plan, at: now)?.selected == [])
        selection.all(in: plan, accepted: true)
        selection.set(items[2], accepted: false)
        selection.set(items[1], accepted: true)
        let decision = try #require(selection.decision(for: plan, at: now))
        #expect(decision.selected == [items[0].id, items[3].id])
        #expect(decision.fingerprint == plan.fingerprint && decision.id == plan.id)
        #expect(selection.decision(for: plan, at: plan.expires) == nil)
        plan.sequence += 1
        #expect(selection.decision(for: plan, at: now) == nil)
    }
}
