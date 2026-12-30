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

extension VerifiedSourceTableTests {
    @Test func pinnedWeeklyRowsAreCheckedAtEachUseFromBothClients() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/week.csv")
        let csv = try String(contentsOf: input, encoding: .utf8)
        var fixture = try await MixedReplySourceTests.Fixture(root, question: "写一份阅读周报，附上逐日明细。", csv: csv)
        let offer = try #require(fixture.plan.presentationOffer)
        let key = try #require(fixture.plan.trace.sources.first { $0.location.id == fixture.source.first.id }?.id)
        let reply = try fixture.complete(offer.header + "\n" + #"""
        {"summary":"This text cannot provide verified rows.","blocks":[
          {"kind":"table","source":"\#(key)","fallback":"Unverified rows"}]}
        """#)
        let scope = fixture.request.scope
        let second = PairedDevice(name: "Reader")
        fixture.state.app.devices.append(second)
        let block = try #require(reply.presentation?.blocks.first { $0.kind == "table" })
        #expect(block.payload?["key"] == .string(key) && !block.fallback.contains("Unverified"))
        let reference = try #require(block.artifact)
        func request(_ purpose: ArtifactPurpose) -> ArtifactAccess {
            ArtifactAccess(workspaceID: scope.workspaceID, areaID: scope.areaID, chatID: scope.chatID,
                           messageID: reply.id, reference: reference, purpose: purpose)
        }
        let state = fixture.state
        var revoked = state
        let document = fixture.source.first.id
        revoked.documents?.removeAll { $0.id == document }
        var stale = state
        stale.context.requests[reply.id]?.attemptID = UUID()
        for device in [fixture.request.deviceID, second.id] {
            for purpose: ArtifactPurpose in [.display, .cite, .copy, .export] {
                let access = request(purpose)
                let record = try state.requireArtifact(access, deviceID: device)
                let bytes = try ArtifactFiles(directory: root).read(record)
                let source = try #require(ChatSourceTable(block: block, csv: bytes))
                #expect(source.week == Array(0..<7))
                #expect(source.table.rows.map { $0[2].intValue } == [25,40,55,20,30,65,45])
                #expect(throws: (any Error).self) { try revoked.requireArtifact(access, deviceID: device) }
                #expect(throws: (any Error).self) { try stale.requireArtifact(access, deviceID: device) }
                #expect(throws: (any Error).self) { try state.requireArtifact(access, deviceID: UUID()) }
            }
            for purpose: ArtifactPurpose in [.model, .run, .edit] {
                #expect(throws: (any Error).self) { try state.requireArtifact(request(purpose), deviceID: device) }
            }
        }
    }
}
