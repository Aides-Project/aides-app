import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SyncRevisionTests {
    @Test func staleUpdatesCannotUndoDeletionEvenAfterRestart() throws {
        let item = CJ.string("canonical")
        var checkpoint = SyncCheckpoint(lock:"grant", queryVersion:"v2", mode:.delta, selector:"library")
        try checkpoint.accept(.page([
            .versioned("item", item, revision:3),
            .versioned("item", .string("stale"), revision:2),
            .versioned("item", item, revision:3)
        ], next:nil, baseline:"3"))
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows == ["item":item])
        try checkpoint.accept(.page([.versioned("item", nil, revision:4)], next:"p2", baseline:nil))
        let id = UUID()
        var workspace = ComponentWorkspace()
        try workspace.saveCheckpoint(checkpoint, for:id)
        var resumed = try #require(try workspace.checkpoint(id))
        #expect(resumed.committed?.rows == ["item":item])
        try resumed.accept(.page([.versioned("item", item, revision:3)], next:nil, baseline:"4"))
        try resumed.publish()
        #expect(resumed.committed?.rows == [:])
        #expect(resumed.committed?.revisions == ["item":4])
        #expect(throws: ComponentAdapterError.conflict) {
            try resumed.accept(.page([.upsert("item", item)], next:nil, baseline:"5"))
        }
        try resumed.accept(.page([.versioned("item", item, revision:5)], next:nil, baseline:"5"))
        try resumed.publish()
        #expect(resumed.committed?.rows == ["item":item])
    }

    @Test func invalidOrConflictingPageAdvancesNeitherRowsNorCursor() throws {
        var sync = SyncCheckpoint(lock:"grant",queryVersion:"v1",mode:.delta,selector:nil)
        try sync.accept(.page([.versioned("é", nil, revision:2)], next:"second", baseline:nil))
        for change in [SyncChange.versioned("é", .string("bad"), revision:2),
                       .versioned("e\u{301}", nil, revision:3), .versioned("bad", nil, revision:-1)] {
            #expect(throws: ComponentAdapterError.self) {
                try sync.accept(.page([.versioned("new", .int(1), revision:2), change], next:"third", baseline:nil))
            }
            #expect(sync.cursor.next == "second")
            #expect(sync.draft?.data.rows == [:])
            #expect(sync.draft?.data.revisions == ["é":2])
            #expect(sync.draft?.pages == 1)
        }
        try sync.accept(.page([], next:"third", baseline:nil))
        try sync.accept(.page([], next:nil, baseline:"2"))
        try sync.publish()
        try sync.accept(.expired)
        #expect(sync.committed?.revisions == ["é":2])
        try sync.accept(.page([], next:nil, baseline:"fresh"))
        try sync.publish()
        #expect(sync.committed?.revisions == nil)
    }

    @Test func longRunningDeletionHistoryCompactsOnlyThroughACompleteRescan() throws {
        var sync = SyncCheckpoint(lock:"grant",queryVersion:"v1",mode:.delta,selector:nil)
        try sync.accept(.page([.versioned("live", .int(1), revision:1)], next:nil, baseline:"1"))
        try sync.publish()
        for page in 0..<2 {
            let changes = (0..<2048).map { SyncChange.versioned("d-\(page)-\($0)", nil, revision:2) }
            try sync.accept(.page(changes, next:"next-\(page)", baseline:nil))
        }
        #expect(sync.cursor == ServiceSyncCursor(baseline:nil, next:nil))
        #expect(sync.draft?.rebuilding == true)
        #expect(sync.committed?.rows == ["live":.int(1)])
        #expect(throws: ComponentAdapterError.invalid) { try sync.publish() }
        try sync.accept(.page([.versioned("new", .int(3), revision:3)],next:nil,baseline:"3"))
        try sync.publish()
        #expect(sync.committed?.revisions == ["new":3])
        #expect(sync.committed?.rows == ["new":.int(3)])
    }

    @Test func selectorsAreOpaqueEvenWhenUnicodeEquivalent() {
        #expect(SyncCheckpoint.sameSelector(nil, nil))
        #expect(SyncCheckpoint.sameSelector("exact", "exact"))
        #expect(!SyncCheckpoint.sameSelector("", nil))
        #expect(!SyncCheckpoint.sameSelector("é", "e\u{301}"))
    }

    @Test func opaqueVersionComparisonPreservesDraftAndRequiresExplicitResolution() throws {
        let draft = SyncDraft(id:"entry", baseVersion:"é", content:.string("local"))
        let remote = CJ.object(["id":.string("entry"), "title":.string("server")])
        let same = try draft.compare(remote:remote, version:"é")
        #expect(try same.requireUnchanged() == "é")
        let changed = try draft.compare(remote:remote, version:"e\u{301}")
        #expect(changed.remote == remote)
        let deleted = try draft.compare(remote:nil, version:nil)
        for result in [changed,deleted] {
            #expect(result.conflict)
            #expect(result.draft == .string("local"))
            #expect(throws: ComponentAdapterError.conflict) { try result.requireUnchanged() }
        }
        #expect(throws: ComponentAdapterError.invalid) { try draft.compare(remote:remote, version:nil) }
        #expect(throws: ComponentAdapterError.invalid) {
            try draft.compare(remote:.object(["id":.string("other")]), version:"é")
        }
    }
}
