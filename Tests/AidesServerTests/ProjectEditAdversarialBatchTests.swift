import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdversarialBatchTests {
    private typealias Tool = ProjectEditToolGatewayTests.Tool

    enum Boundary: CaseIterable, Sendable {
        case direct, extraItem, extraByte, oversized

        var sizes: [Int] {
            // Exactly 16 files at the combined limit with each version in bounds.
            var values = Array(repeating: ProjectEditBudget.directTotalBytes / 16, count: 16)
            switch self {
            case .direct: break
            case .extraItem:
                values[0] -= 1
                values.append(1)
            case .extraByte: values[0] += 1
            case .oversized: values[15] = ProjectEditBudget.hardFileBytes + 1
            }
            return values
        }
    }

    @Test(arguments: Boundary.allCases)
    func fullRequestBudgetPrecedesFirstFileAndCannotBeSplit(_ boundary: Boundary) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let sizes = boundary.sizes
        let names = sizes.indices.map { "chapter\($0).md" }
        let tool = try await Tool(f, directive: .files(.create, names))
        let commands = try zip(names, sizes).map { name, size in
            try tool.edit(name, String(repeating: "x", count: size), new: true)
        }
        func checkVacancies() {
            for name in names {
                #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: name).path))
            }
        }
        await #expect(throws: (any Error).self) { try await tool.execute(Array(commands.prefix(15))) }
        checkVacancies()
        #expect(try await tool.execute(nil) == nil)

        switch boundary {
        case .oversized:
            await #expect(throws: (any Error).self) { try await tool.execute(commands) }
            #expect(try await tool.execute(nil) == nil)
            checkVacancies()
        case .extraByte, .extraItem:
            await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
            let pending = try await tool.batch()
            #expect(pending.receipts.isEmpty && pending.selected == nil)
            #expect(pending.plan.items.map(\.name) == names)
            checkVacancies()
            let no = ProjectEditDecision(id: pending.plan.id, fingerprint: pending.plan.fingerprint,
                                         sequence: 1, selected: [])
            let denied = try await tool.batch(no)
            #expect(denied.plan.items.allSatisfy { $0.status == .denied })
            checkVacancies()
        case .direct:
            let plan = try #require(try await tool.execute(commands))
            #expect(plan.items.map(\.name) == names)
            #expect(plan.items.allSatisfy { $0.status == .verified })
            let first = try await tool.batch()
            #expect(first.automatic && first.approver == nil)
            #expect(try await tool.execute(commands) == plan)
            #expect(try await tool.batch() == first)
            for (name, size) in zip(names, sizes) {
                let bytes = try Data(contentsOf: f.folder.appending(path: name))
                #expect(bytes == Data(repeating: 120, count: size))
            }
        }
    }

    @Test(arguments: [true, false])
    func secretInEitherVersionBlocksEntireGroup(_ inOriginal: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let path = f.folder.appending(path: "sample.md")
        let plain = "synthetic test notes\n"
        let sensitive = plain + "password: fixture-only\n"
        let original = Data((inOriginal ? sensitive : plain).utf8)
        try original.write(to: path)
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .create, name: "summary.md"), .init(kind: .modify, name: "sample.md")]))
        if inOriginal {
            let offered = try? await tool.gateway.projectToolOffer(claim: tool.claim, model: f.model, store: f.service.store)
            let denied = offered == nil
            #expect(denied)
        }
        let commands = try [tool.edit("summary.md", plain, new: true),
                            tool.edit("sample.md", inOriginal ? plain : sensitive)]
        await #expect(throws: (any Error).self) { try await tool.execute(commands) }
        #expect(try await tool.execute(nil) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "summary.md").path))
        #expect(try Data(contentsOf: path) == original)
    }

    @Test func movingAnAncestorOutsideTheGrantVoidsAWaitingDecisionForAllFiles() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let old = f.folder.appending(path: "reading")
        let outside = f.root.appending(path: "detached")
        let file = "templates/report.md"
        let original = Data("weekly highlights 1".utf8)
        func makeTree() throws {
            let path = old.appending(path: file)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try original.write(to: path)
        }
        try makeTree()
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .create, name: "summary.md"), .init(kind: .modify, name: "reading/templates/report.md")]), mode: .ask)
        let commands = try [tool.edit("summary.md", "title", new: true),
                            tool.edit("reading/" + file, "weekly highlights 2")]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let pending = try await tool.batch()
        let yes = ProjectEditDecision(id: pending.plan.id, fingerprint: pending.plan.fingerprint,
                                      sequence: 1, selected: pending.plan.items.map(\.id))
        try FileManager.default.moveItem(at: old, to: outside)
        try makeTree()
        await #expect(throws: (any Error).self) { try await tool.batch(yes) }
        #expect(try await tool.batch() == pending)
        #expect(try Data(contentsOf: old.appending(path: file)) == original)
        #expect(try Data(contentsOf: outside.appending(path: file)) == original)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "summary.md").path))
    }
}
