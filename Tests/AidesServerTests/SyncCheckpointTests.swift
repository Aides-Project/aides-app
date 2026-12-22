import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SyncCheckpointTests {
    @Test func resumedDeltaCoalescesPageRepetitionDeletesAndRenames() throws {
        var checkpoint = SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "test")
        try checkpoint.accept(.page([.upsert("a", .string("before")), .upsert("b", .int(1))], next:nil, baseline:"first"))
        try checkpoint.publish()
        let updates: [SyncChange] = [.upsert("a", .string("after")), .delete("b")]
        try checkpoint.accept(.page(updates, next:"middle", baseline:nil))
        var workspace = ComponentWorkspace()
        let id = UUID()
        try workspace.saveCheckpoint(checkpoint, for:id)
        var resumed = try #require(try workspace.checkpoint(id))
        #expect(resumed.cursor == ServiceSyncCursor(baseline:"first", next:"middle"))
        #expect(resumed.committed?.rows.count == 2)
        #expect(throws: ComponentAdapterError.conflict) {
            try resumed.accept(.page(updates, next:"middle", baseline:nil))
        }
        #expect(throws: ComponentAdapterError.invalid) { try resumed.publish() }
        try resumed.accept(.page(updates, next:nil, baseline:"second"))
        #expect(resumed.committed?.token == "first")
        try resumed.publish()
        #expect(resumed.committed?.rows == ["a":.string("after")])
        #expect(resumed.committed?.token == "second")
        try resumed.accept(.page([.delete("a")], next:"next", baseline:nil))
        try resumed.accept(.expired)
        #expect(resumed.cursor == ServiceSyncCursor(baseline:nil, next:nil))
        #expect(resumed.committed?.token == "second")
        #expect(throws: ComponentAdapterError.conflict) { try resumed.accept(.expired) }
        try resumed.accept(.page([.upsert("c",.bool(true))], next:nil, baseline:"rebuilt"))
        try resumed.publish()
        #expect(resumed.committed?.rows == ["c":.bool(true)])
    }

    @Test func conditionalAndBoundedSnapshot() throws {
        var checkpoint = SyncCheckpoint(lock:"grant", queryVersion:"v1", mode:.snapshot, selector:nil)
        #expect(throws: ComponentAdapterError.conflict) { try checkpoint.accept(.unchanged) }
        try checkpoint.accept(.page([.upsert("old",.bool(true))], next:nil, baseline:"tag"))
        try checkpoint.publish()
        try checkpoint.accept(.unchanged)
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows["old"] == .bool(true))
        try checkpoint.accept(.page([], next:nil, baseline:nil))
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows == [:])
        #expect(throws: ComponentAdapterError.invalid) {
            try checkpoint.accept(.page([], next:nil, baseline:"https://test.invalid/ticket"))
        }
        #expect(throws: ComponentAdapterError.conflict) {
            try checkpoint.accept(.page([.upsert("é",.int(1)),.delete("e\u{301}")], next:nil, baseline:nil))
        }
        var workspace = ComponentWorkspace()
        try checkpoint.accept(.page([.upsert("huge",.string(String(repeating:"x",count:512 << 10)))], next:nil, baseline:nil))
        #expect(throws: ComponentAdapterError.limit) { try workspace.saveCheckpoint(checkpoint,for:UUID()) }
        #expect(workspace.sync == nil)
    }
}
