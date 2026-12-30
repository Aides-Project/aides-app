import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments: ["note","hue","title"])
    func oneScalarPerReceipt(_ column: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Check the selected records.",only:"Harbor")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var session = seed
        _ = try session.prepareLookup(model:f.model)
        let handle = try #require(session.offers.first { $0.op == "read_operation" }?.handle)
        let args = #"{"limit":1,"filter":{"title":"North"}}"#
        for name in ["", "id", "version", "other", "Note", "notes", "title,hue", "hue\nnote"] {
            let command = read(handle,args,column:name)
            await #expect(throws:LookupFailure.self) { try await session.evaluate(command,latest:live) }
        }
        await #expect(throws:LookupFailure.self) {
            try await session.evaluate(read(handle,#"{"limit":1,"fields":["title"]}"#,column:column),latest:live)
        }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        _ = try await session.evaluate(read(handle,args,column:column),latest:live)
        let reply = try session.plan(.reply,model:f.model)
        let block = try #require(reply.input.blocks.first { $0.kind == .reference })
        let result = try JSONDecoder().decode(CJ.self,from:Data(block.text.utf8))
        let expected = ["note":"Harbor-new","title":"North","hue":"green"]
        let value = try #require(expected[column])
        #expect(result["items"] == .array([.object([column:.string(value)])]))
        let receipts = await live().agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts[0].1["preview"]?.stringValue == block.text)
    }

    @Test func changingOnlyAColumnChangesTheReceiptKey() throws {
        let target = SourceLocation(UUID(),version:4,position:"deck")
        func key(_ column: String?) throws -> String {
            let request = try #require(try Lookup.parse(read("o1",#"{"limit":1}"#,column:column)).first)
            return try request.key(for:target)
        }
        let values = try [key(nil),key("title"),key("note")]
        #expect(Set(values).count == 3)
        #expect(try key("note") == values.last)
    }
}
