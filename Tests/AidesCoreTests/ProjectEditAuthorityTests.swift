import Foundation
import Testing
@testable import AidesCore

struct ProjectEditAuthorityTests {
    @Test func readOnlyAndExclusionsApplyToBothEndpoints() throws {
        let limited = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["Café", "lib/内测"])
        try limited.validate()
        #expect(limited.includes("lib/公开/readme.md"))
        #expect(!limited.includes("cafe\u{301}/readme.md"))
        #expect(!limited.allows(.move, path: "lib/内测/a", destination: "b"))
        #expect(!limited.allows(.move, path: "a", destination: "LIB/内测/b"))
        #expect(limited.allows(.move, path: "lib/a", destination: "b"))
        #expect(!limited.allows(.modify, path: "a", destination: "b"))
        let flat = ProjectEditAccess(mode: .direct, recursive: false, operations: [.create, .delete])
        #expect(flat.allows(.create, path: "report.txt"))
        #expect(!flat.allows(.modify, path: "report.txt"))
        #expect(!flat.includes("lib/report.txt"))
        let read = ProjectEditAccess(mode: .readOnly, recursive: true)
        try read.validate()
        #expect(read.includes("report.txt"))
        #expect(read.operations.isEmpty)
        #expect(!read.allows(.create, path: "report.txt"))
        let decoded = try JSONDecoder().decode(ProjectEditAccess.self, from: JSONEncoder().encode(read))
        #expect(decoded == read)
        for path in ["", "/a", "a//b", "a/", "../a", "a/./b", "a\\b", "a／b", ".git/config", "CHECK.sh", "x.pem"] {
            #expect(!limited.includes(path))
            #expect(throws: (any Error).self) {
                try ProjectEditAccess(mode: .direct, recursive: true, exclusions: [path]).validate()
            }
        }
        #expect(throws: (any Error).self) {
            try ProjectEditAccess(mode: .direct, recursive: true, exclusions: ["one", "One"]).validate()
        }
    }

    @Test func oneWayGrantsCannotBeIssuedOrUsedToWrite() throws {
        for mode in [ProjectEditMode.ask, .direct] {
            for kind in [ProjectEditKind.create, .delete] {
                let legacy = ProjectEditAccess(mode: mode, recursive: true, operations: [kind, .modify])
                let encoded = try ComponentJSON.encoding(legacy)
                let restored = try JSONDecoder().decode(ProjectEditAccess.self, from: JSONEncoder().encode(encoded))
                try restored.validate()
                #expect(restored == legacy)
                #expect(!restored.allows(kind, path: "docs/report.txt"))
                #expect(restored.allows(.modify, path: "docs/report.txt"))
                #expect(!restored.permits(.init(mode: mode, recursive: true, operations: [.create, .delete])))
                #expect(throws: (any Error).self) { try ProjectEditAccess.selection(encoded) }
                let change = ProjectEditFolderChange(area: UUID(), target: UUID(), previous: UUID(),
                                                     ticket: nil, access: legacy)
                #expect(throws: (any Error).self) { try change.validate() }
            }
            for kinds: [ProjectEditKind] in [[.modify], [.move], [.create, .delete]] {
                let access = ProjectEditAccess(mode: mode, recursive: true, operations: kinds)
                let selected = try ProjectEditAccess.selection(ComponentJSON.encoding(access))
                #expect(selected == access)
                for kind in ProjectEditKind.allCases {
                    let destination = kind == .move ? "archive/report.txt" : nil
                    #expect(access.allows(kind, path: "docs/report.txt", destination: destination) == kinds.contains(kind))
                }
            }
        }
    }

    private func entry(_ before: Int = 0, _ after: Int = 1, id: UUID = UUID()) -> ProjectEditItem {
        ProjectEditItem(id: id, kind: .modify, name: "notes.md", destination: nil,
                        before: nil, after: nil, beforeDigest: "before", afterDigest: "after",
                        beforeBytes: before, afterBytes: after, status: .pending)
    }

    @Test func oneTurnCannotBeSplitOrReplayedForMoreAllowance() {
        let group = (0..<16).map { _ in entry() }
        #expect(ProjectEditBudget.classify(group) == .ordinary)
        #expect(ProjectEditBudget.classify([entry()], prior: group) == .review)
        #expect(ProjectEditBudget.classify(group + [entry()]) == .review)
        var prior = group
        prior[0].status = .verified
        #expect(ProjectEditBudget.classify([group[0]], prior: prior) == .ordinary)
        #expect(ProjectEditBudget.classify([entry(0, 2, id: group[0].id)], prior: prior) == .blocked)
        #expect(ProjectEditBudget.classify([group[0], group[0]]) == .blocked)
        #expect(ProjectEditBudget.classify([]) == .blocked)
        #expect(ProjectEditBudget.classify((0..<64).map { _ in entry() }) == .review)
        #expect(ProjectEditBudget.classify((0..<65).map { _ in entry() }) == .blocked)
    }

    @Test func directAndHardLimitsCountBothVersions() {
        let direct = 64 << 10, hard = 1 << 20
        let full = [entry(direct, direct), entry(direct, direct)]
        #expect(ProjectEditBudget.classify(full) == .ordinary)
        #expect(ProjectEditBudget.classify(full + [entry()]) == .review)
        #expect(ProjectEditBudget.classify([entry()], prior: full) == .review)
        #expect(ProjectEditBudget.classify([entry(direct + 1, 0)]) == .review)
        #expect(ProjectEditBudget.classify([entry(0, direct + 1)]) == .review)
        let large = [entry(hard, hard), entry(hard, hard)]
        #expect(ProjectEditBudget.classify(large) == .review)
        #expect(ProjectEditBudget.classify(large + [entry()]) == .blocked)
        #expect(ProjectEditBudget.classify([entry(hard + 1, 0)]) == .blocked)
        #expect(ProjectEditBudget.classify([entry(0, hard + 1)]) == .blocked)
        #expect(ProjectEditBudget.classify([entry(Int.max, Int.max)]) == .blocked)
        #expect(ProjectEditBudget.classify([entry(-1, 0)]) == .blocked)
    }
}
