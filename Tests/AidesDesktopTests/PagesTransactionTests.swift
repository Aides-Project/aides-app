import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct PagesTransactionTests {
    private func run(_ f: PagesFixture, operation: String, fields: [String: ComponentJSON],
                     version: String = "current") throws -> PagesTransaction.Result {
        let plan = try PagesPlan(operation: operation, input: .object(fields))
        let transaction = PagesTransaction(plan: plan, generation: f.generation, version: version, document: f.copy,
                                           image: f.image, output: f.output)
        return try f.session(operation).run { try transaction.perform($0) }
    }

    @Test func stagedCreationReopensAndChecksBeforeReceipt() throws {
        let f = try PagesFixture()
        let output = try run(f, operation: "create", fields: ["name": .string("新建.pages"), "text": .string("Monthly report")])
        #expect(f.saved)
        #expect(f.closed == ["staged", "reopened"])
        #expect(f.openCount == 0)
        #expect(output.value["pages"] == .number(1))
        #expect(output.value["status"] == nil && output.value["text"] == nil)
        #expect(try Data(contentsOf: f.copy) == Data([0x50, 0x4b, 3, 4, 1]))
    }

    @Test func inspectAndOpenHaveDistinctWindowLifetimes() throws {
        let f = try PagesFixture()
        let summary = try run(f, operation: "inspect", fields: [:])
        #expect(summary.value["text"] == nil)
        #expect(f.closed == ["staged"])
        let g = try PagesFixture()
        let opened = try run(g, operation: "open", fields: ["version": .string("current")])
        #expect(opened.value["status"] == .string("opened"))
        #expect(g.closed.isEmpty && g.openCount == 1 && !g.saved)
    }

    @Test func staleRevisionFailsBeforeOpen() throws {
        let f = try PagesFixture()
        #expect(throws: AppleFailure.conflict) {
            try run(f, operation: "savecopy", fields: ["version": .string("old"), "name": .string("copy.pages")])
        }
        #expect(f.closed.isEmpty && f.openCount == 0 && !f.saved)
    }

    @Test func formatCodesArePinnedAndAnnotationsAreExcluded() throws {
        for (format, suffix, code) in [("word", "docx", "Pwrd"), ("epub", "epub", "Pepu"), ("pdf", "pdf", "Ppdf")] {
            let f = try PagesFixture()
            f.suffix = suffix
            let response = try run(f, operation: "export", fields: [
                "version": .string("current"), "name": .string("test." + suffix), "format": .string(format)
            ])
            #expect(f.exported == automationCode(code))
            #expect(f.closed == ["staged"] && !f.saved)
            #expect(response.export?.pages == 1)
        }
    }
}
