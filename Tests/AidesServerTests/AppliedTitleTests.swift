import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments: [false,true], [false,true])
    func receiptsPairTitleAndCellThroughPlanningAndRecovery(_ reverse: Bool, _ equal: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f, "Compare East and North.", only:"Harbor", equalHues:equal)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        let target = try #require(turn.catalog.operations.first { $0.component == "Harbor Index" })
        let east = #"{"limit":1,"filter":{"title":"East"}}"#
        let north = #"{"limit":1,"where":[{"field":"title","op":"eq","value":"North"}]}"#
        let readings = [("East",east,"red"), ("North",north,equal ? "red" : "green")]
        var commands = [String]()
        var expected = [String:(String,String)]()
        for (title,input,hue) in readings {
            let op = try #require(try Lookup.parse(read(handle,input,column:"hue")).first)
            expected[try op.key(for:target.location)] = (title,hue)
            commands.append(#"{"op":"read_operation","handle":"\#(handle)","column":"hue","input":\#(input)}"#)
        }
        if reverse { commands.reverse() }
        _ = try await turn.evaluate(#"{"requests":[\#(commands.joined(separator:","))]}"#,latest:live)
        let rows = (await live()).agentReceipts(claim.run.id)
        try #require(rows.count == 2)
        let bytes = try AppJSON.encoder().encode(turn.evidence())
        let checkpoint = String(decoding:bytes,as:UTF8.self)
        #expect(!checkpoint.contains("North") && !checkpoint.contains("East"))
        let proof = try AppJSON.decoder().decode(VerifiedEvidence.self, from:bytes)
        var restored = seed
        try await restored.restore(proof,latest:live)
        for var session in [turn,restored] {
            let next = try session.plan(.lookup,model:f.model)
            let progress = next.input.blocks.filter { $0.kind == .progress }.map(\.text).joined()
            let reply = try session.plan(.reply,model:f.model)
            let refs = reply.input.blocks.filter { $0.kind == .reference }
            let verified = try #require(reply.fittedReads?.reads)
            try #require(verified.count == 2 && refs.count == 2 && Set(refs.map(\.citation)).count == 2)
            for read in verified {
                let (title,hue) = try #require(expected[read.fingerprint])
                let row = try #require(rows.first { $0.1["actionKey"]?.text == read.fingerprint }?.1)
                let source = try #require(reply.trace.sources.first { $0.location == read.points.first?.location })
                let text = try #require(refs.first { $0.citation == source.id }?.text)
                #expect(row["preview"]?.stringValue == text && progress.contains(text))
                let value = try JSONDecoder().decode(CJ.self, from:Data(text.utf8))
                #expect(value["applied"]?["titleEquals"] == .string(title))
                #expect(value["items"] == .array([.object(["hue":.string(hue)])]))
                #expect(!text.contains("Harbor-") && !text.contains("Q17") && !text.contains("Q74"))
            }
        }
        var changed = await live()
        var binding = target.binding
        binding.enabled = false
        try changed.bind(binding)
        let retired = fixedState(changed)
        var blocked = seed
        await #expect(throws:(any Error).self) { try await blocked.restore(proof,latest:retired) }
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }

    @Test(arguments: [
        (#"{"limit":1,"filter":{"title":"West"}}"#, "West", 0, 0),
        (#"{"limit":1,"offset":1,"filter":{"title":"East"}}"#, "East", 1, 1),
        (#"{"limit":1,"filter":{"title":"North"}}"#, "", 0, 1),
        (#"{"limit":1,"filter":{"title":"East","hue":"red"}}"#, "", 0, 1),
        (#"{"limit":1,"where":[{"field":"title","op":"ne","value":"East"}]}"#, "", 0, 1)
    ])
    func onlyTheExecutedLiteralCanIdentifyAFilter(_ example:(String,String,Int,Int)) async throws {
        let (input,title,offset,total) = example
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f, "Compare East and West.", only:"Harbor")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        // An ungranted column cannot create a proof for either title.
        await #expect(throws: LookupFailure.self) {
            try await turn.evaluate(read(handle,input,column:"undefined"),latest:live)
        }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(read(handle,input,column:"hue"),latest:live)
        let reply = try turn.plan(.reply,model:f.model)
        let text = try #require(reply.input.blocks.first { $0.kind == .reference }?.text)
        let value = try JSONDecoder().decode(CJ.self, from:Data(text.utf8))
        let applied = try #require(value["applied"])
        #expect(applied["filtered"] == .bool(true))
        #expect(applied["limit"] == .int(1) && applied["offset"] == .int(offset))
        #expect(applied["titleEquals"]?.stringValue == (title.isEmpty ? nil : title))
        #expect(!text.contains("North") && !text.contains("Harbor-"))
        #expect(value["total"] == .int(total))
        #expect(value["partial"] == .bool(offset > 0))
        if total == 0 || offset == 1 {
            #expect(value["items"] == .array([]))
            #expect(reply.fittedReads?.reads.first?.outcome == .noMatch)
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}

extension RecordBindingTests {
    @Test(arguments: [false, true], [3, 280])
    func intactPlanningPageWithAndWithoutFilters(_ filtered: Bool, _ length: Int) throws {
        let value = String(repeating: "海", count: length)
        var page: [String: CJ] = ["revision": .int(2), "total": .int(3), "partial": .bool(false),
            "items": .array(["open", "done", value].map { .object(["status": .string($0)]) })]
        if filtered { page["applied"] = .object(["filtered": .bool(true), "limit": .int(3), "offset": .int(0)]) }
        let receipt = String(decoding: try JSONEncoder.sortedComponent(.object(page)), as: UTF8.self)
        let preview = try RecordRestriction.planningExcerpt(receipt)
        #expect(preview == receipt)
        let legacy = try RecordRestriction.planningExcerpt(receipt, legacy: true)
        let json = try JSONDecoder().decode(CJ.self, from: Data(legacy.utf8))
        if length == 3 {
            #expect(legacy == receipt)
        } else {
            #expect(json["items"] == nil && json["rowsOmitted"] == .bool(true))
            #expect(!legacy.contains("海"))
        }
        #expect(json["applied"] == page["applied"])
        #expect(json["total"] == .int(3) && json["partial"] == .bool(false))
    }
}
