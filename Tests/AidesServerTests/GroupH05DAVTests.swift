import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH05DAVTests {
    @Test(arguments: ["caldav", "carddav", "nextcloud"])
    func opaqueDAVWatermarksResumeWithoutURLReconstruction(_ profile: String) throws {
        var checkpoint = SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "book")
        let base = "http://sabre.io/ns/sync/001"
        let page = "https://provider.test/sync/%2f?x=%2B"
        try checkpoint.accept(.page([.upsert("a", .bool(true))], next: nil, baseline: base), profile: profile)
        try checkpoint.publish()
        try checkpoint.accept(.page([.upsert("b", .bool(true))], next: page, baseline: nil), profile: profile)
        let saved = try EncodedSyncCheckpoint(checkpoint)
        var resumed = try JSONDecoder().decode(SyncCheckpoint.self, from: saved.bytes)
        #expect(resumed.cursor == ServiceSyncCursor(baseline: base, next: page))
        for repeated in [base, page] {
            #expect(throws: ComponentAdapterError.conflict) {
                try resumed.accept(.page([.delete("a")], next: repeated, baseline: nil), profile: profile)
            }
            #expect(resumed.draft?.data.rows.count == 2)
        }
        #expect(throws: ComponentAdapterError.conflict) {
            try resumed.accept(.page([], next: nil, baseline: base), profile: profile)
        }
        #expect(throws: ComponentAdapterError.conflict) {
            try resumed.accept(.page([.delete("a")], next: nil, baseline: page), profile: profile)
        }
        var final = resumed
        try final.accept(.page([], next: nil, baseline: page), profile: profile)
        try final.publish()
        #expect(final.committed?.token == page && final.committed?.rows.count == 2)
        try resumed.accept(.expired, profile: profile)
        #expect(resumed.committed?.token == base && resumed.committed?.rows.count == 1)
        #expect(resumed.cursor == ServiceSyncCursor(baseline: nil, next: nil))
    }

    @Test func rejectsUnsafeTokensAndNonDAVLinks() throws {
        var sync = SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "book")
        for raw in ["file:///path", "https://user:pass@provider.test/token", "https://host/#x",
                    "http://provider.test/\n", String(repeating: "x", count: 4097)] {
            #expect(throws: ComponentAdapterError.invalid) {
                try sync.accept(.page([], next: nil, baseline: raw), profile: "caldav")
            }
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try sync.accept(.page([], next: nil, baseline: "http://sabre.io/ns/sync/1"), profile: "jira")
        }
        #expect(sync.draft == nil && sync.committed == nil)
    }

    @Test func conditionalChangesRetainDraftAcrossSecondEditorAndDeletion() throws {
        let remote = CJ.object(["id": .string("a")])
        let draft = SyncDraft(id: "a", baseVersion: #""one""#, content: .string("mine"))
        let first = try draft.compare(remote: remote, version: #""one""#)
        #expect(try first.requireStrongETag() == #""one""#)
        for second in [try draft.compare(remote: remote, version: #""two""#),
                       try draft.compare(remote: nil, version: nil)] {
            #expect(throws: ComponentAdapterError.conflict) { try second.requireStrongETag() }
            #expect(second.draft == draft.content)
        }
        for tag in ["*", #"W/"one""#, #""one","two""#, "raw"] {
            let weak = SyncDraft(id: "a", baseVersion: tag, content: draft.content)
            let match = try weak.compare(remote: remote, version: tag)
            #expect(throws: ComponentAdapterError.conflict) { try match.requireStrongETag() }
        }
    }
}
