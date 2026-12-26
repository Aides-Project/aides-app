import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH05LeaseTests {
    @Test func canonicallyEquivalentFiltersDoNotShareACache() throws {
        let first = CJ.object(["filter": .array([.string("é")]), "limit": .int(2)])
        let reordered = CJ.object(["limit": .int(2), "filter": .array([.string("é")])])
        let other = CJ.object(["limit": .int(2), "filter": .array([.string("e\u{301}")])])
        #expect(try SyncCheckpoint.sameInput(first, reordered))
        #expect(try !SyncCheckpoint.sameInput(first, other))
    }

    @Test func privatePagingDoesNotInvalidateReaderButQueryChangesDo() throws {
        var checkpoint = SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "é")
        #expect(throws: ComponentAdapterError.denied) { try checkpoint.publicationDigest() }
        try checkpoint.accept(.page([.upsert("one", .int(1))], next: nil, baseline: "1"))
        try checkpoint.publish()
        let first = try checkpoint.publicationDigest()
        try checkpoint.accept(.page([.upsert("two", .int(2))], next: "cursor", baseline: nil))
        #expect(try checkpoint.publicationDigest() == first)
        for other in [
            SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "e\u{301}"),
            SyncCheckpoint(lock: "grant", queryVersion: "v2", mode: .delta, selector: "é"),
            SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .snapshot, selector: "é"),
            SyncCheckpoint(lock: "other", queryVersion: "v1", mode: .delta, selector: "é")
        ] {
            var changed = other
            changed.committed = checkpoint.committed
            #expect(try changed.publicationDigest() != first)
        }
    }

    @Test func cancelledCheckpointNeverExposesPartialChanges() async throws {
        let job = Task {
            var checkpoint = SyncCheckpoint(lock: "grant", queryVersion: "v1", mode: .delta, selector: "book")
            try checkpoint.accept(.page([.upsert("one", .int(1))], next: "cursor", baseline: nil))
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) {
                try checkpoint.accept(.page([.delete("one")], next: nil, baseline: "end"))
            }
            #expect(checkpoint.draft?.data.rows["one"] == .int(1) && checkpoint.cursor.next == "cursor")
            #expect(checkpoint.committed == nil)
        }
        try await job.value
    }
}
