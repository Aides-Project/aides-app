import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CenterHierarchyTests {
    private typealias JSON = ComponentJSON

    @Test func groupingDoesNotOmitDistinctRecipientsOrUnknownTargets() {
        let operation = JSON.object([
            "effects": .array([.string("outbound"), .string("delete")]),
            "destination": .string("https://one.test"),
            "program": .string("local-program"),
            "resources": .array([.string("file")]),
            "connection": .string("account")
        ])
        let records = [operation, operation, operation.updating("destination", .string("https://two.test")),
                       operation.updating("destination", nil)]
        let rows = CenterDeclarationFacts(records).rows
        #expect(rows.map(\.id) == ["effects", "destination", "program", "resources", "connection"])
        let destinations = rows.first { $0.id == "destination" }?.value ?? ""
        #expect(destinations.components(separatedBy: "one.test").count == 2)
        #expect(destinations.contains("two.test"))
        #expect(destinations.contains(ccText("Check the destination during review.", "请在复核时核对外发目标。")))
        #expect(!rows.contains { $0.value.contains(" · ") })
        #expect(CenterDeclarationFacts([]).rows.isEmpty)
    }

    @Test func permissionChangesRetainAllTargetsWithoutRepeatingDescriptions() throws {
        let operations: [JSON] = ["one", "two"].map { id in
            .object(["id": .string(id), "effects": .array([.string("read")]), "execution": .object([
                "adapter": .string("http"), "url": .string("https://old.test/private")
            ])])
        }
        let caps: [JSON] = operations.map { op in
            .object(["operation": .string(op.fieldID), "connector": .string("data"),
                     "adapter": .string("http"), "destination": .string("https://new.test"),
                     "effects": .array([.string("outbound")])])
        }
        let package = JSON.object(["connectors": .object(["data": .object(["operations": .array(operations)])])])
        let entry = JSON.object(["capabilities": .array(caps)])
        let change = try #require(CenterUpdateImpact.comparison(package: package, entry: entry))
        #expect(change.visible.count == 1 && change.details.count == 2)
        #expect(change.visible.allSatisfy { $0.contains("old.test") && $0.contains("new.test") })
        #expect(!(change.visible + change.details).contains { $0.contains("private") || $0.contains(" · ") })
        #expect(CenterUpdateImpact.comparison(package: package.updating("invalid", .bool(true)), entry: entry) == nil)
    }

    @Test func lastCheckTimeIsSeparateFromStatusAndFailure() {
        let summary = CenterCheckSummary(installations: [.object([:])], rows: [], pending: 0, supported: true,
                                         checkedAt: Date(), failure: "test failure", checking: false)
        #expect(summary.detail == "test failure")
        #expect(summary.timeLabel != nil)
        let checking = CenterCheckSummary(installations: [.object([:])], rows: [], pending: 0, supported: true,
                                          checkedAt: Date(), failure: nil, checking: true)
        #expect(checking.timeLabel == nil)
    }
}
