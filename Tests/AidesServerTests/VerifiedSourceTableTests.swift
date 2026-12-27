import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VerifiedSourceTableTests {
    @Test func calendarGroupsKeepSourceOffsetsAndNeverInlineTheDocument() throws {
        let table = try #require(VerifiedReplyTable(csv: """
        day,activity,minutes
        2026-12-27,Sunday,45
        2026-12-21,Private,0
        2026-12-26,Saturday,
        """))
        let block = try #require(table.sourceBlock(id: "detail", key: "R1", chinese: true))
        #expect(block.payload?["week"] == .array([.number(6), .number(0), .number(5)]))
        #expect(block.payload?["sha256"] == .string(ArtifactFormat.digest(table.csv)))
        #expect(block.payload?["key"] == .string("R1"))
        #expect(!String(decoding: try JSONEncoder().encode(block), as: UTF8.self).contains("Private"))
        #expect(block.payload.flatMap(ChatTable.init) == nil)
        #expect(table.sourceBlock(id: "detail", key: "custom", chinese: false) == nil)
    }

    @Test func storageDistinguishesMissingFromEmptyAndRejectsPartialGroups() throws {
        let items: ComponentJSON = .array([
            .object(["item": .string(""), "value": .number(0)]),
            .object(["item": .string("001"), "value": .null])
        ])
        let source = try #require(VerifiedReplyTable(storage: .object(["total": .number(2), "items": items])))
        let block = try #require(source.sourceBlock(id: "detail", key: "R2", chinese: false))
        #expect(block.payload?["types"] == .string("sns-"))
        #expect(block.payload?["week"] == nil)
        let groups: ComponentJSON = .array([.object(["key": .string("x"), "sum": .number(5), "total": .number(2)])])
        #expect(VerifiedReplyTable(storage: .object(["groups": groups, "total": .number(2), "partial": .bool(true)])) == nil)
    }
}
