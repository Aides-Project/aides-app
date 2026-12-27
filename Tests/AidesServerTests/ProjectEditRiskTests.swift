import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditRiskTests {
    private func item(_ before: String?, _ after: String?, name: String = "src/report.py") -> ProjectEditItem {
        .init(id: UUID(), kind: before == nil ? .create : after == nil ? .delete : .modify, name: name,
              destination: nil, before: before, after: after, beforeDigest: nil, afterDigest: nil,
              beforeBytes: before?.utf8.count ?? 0, afterBytes: after?.utf8.count ?? 0, status: .pending)
    }

    @Test func completeCandidateUsesActualChange() {
        let local = item("\u{feff}title = '一'\r\nkeep", "\u{feff}title = '二'\r\nkeep")
        #expect(ProjectEditRiskPolicy.risk([local]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item("A", "")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("甲", "乙")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("Title\n", "   \n")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("", "new")]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item("old", nil)]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("old", "new")]) == .review)
        var first = item("abcdefgh", "abcd1234")
        first.status = .verified
        let second = item("abcd1234", "98761234")
        #expect(ProjectEditRiskPolicy.risk([second]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([second], prior: [first]) == .review)
    }

    @Test func classifyWholeGroupBeforeAuthorization() {
        let plain = item(nil, "def test_zero(): pass", name: "reading/tests/test_weekly.py")
        #expect(ProjectEditRiskPolicy.risk([plain]) == .ordinary)
        for name in ["AGENTS.md", "hooks/pre-push", "Package.swift", "package.json", "policy.json", "run.sh"] {
            #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "x", name: name)]) == .review)
        }
        for name in ["secrets.json", "check.sh", "private.key", "password.txt", "data/../test", ".git/config"] {
            #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "x", name: name)]) == .blocked)
        }
        #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "password: fixture")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item("password: fixture", "ok")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "#!/bin/sh\n")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "bad\0data")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "bad\u{202e}data")]) == .review)
    }

    @Test func largeCandidatesNeverBumpLegacyLimits() {
        let bytes = ProjectEditBudget.directFileBytes
        #expect(ProjectEditRiskPolicy.risk([item(nil, String(repeating: "a", count: bytes))]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item(nil, String(repeating: "a", count: bytes + 1))]) == .review)
        let over = String(repeating: "a", count: ProjectEditBudget.hardFileBytes + 1)
        #expect(ProjectEditRiskPolicy.risk([item(nil, over)]) == .blocked)
        #expect(throws: (any Error).self) {
            try ProjectEditChoice.validate([.init(kind: .create, name: "large.txt", text: over)])
        }
    }
}
