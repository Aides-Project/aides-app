import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH05ZoteroTests {
    typealias Samples = EcoN02ReadTests

    @Test func changedTotalWithUnchangedLibraryVersionCannotTruncateRound() async throws {
        let first = try Samples.api([:]) { _, _, query, _ in
            #expect(query.contains(.init(name: "start", value: "0")))
            let alphabet = Array("ABCDEFGHIJ")
            let rows = (0..<100).map { n in
                let name = "ABCDEF" + String(alphabet[n / 10]) + String(alphabet[n % 10])
                return Samples.row(name)
            }
            return try Samples.response(.array(rows), total: 101)
        }
        var checkpoint = SyncCheckpoint(lock: "grant", queryVersion: ZoteroAPI.queryVersion,
                                        mode: .delta, selector: "users/17")
        try checkpoint.accept(await first.delta(checkpoint.cursor))
        let stored = try EncodedSyncCheckpoint(checkpoint)
        var resumed = try JSONDecoder().decode(SyncCheckpoint.self, from: stored.bytes)
        let cursor = resumed.cursor
        #expect(cursor.next == "3:100:101")
        let truncated = try Samples.api([:]) { _, _, query, _ in
            #expect(query.contains(.init(name: "start", value: "100")))
            return try Samples.response(.array([]), total: 100)
        }
        await #expect(throws: ComponentAdapterError.conflict) { try await truncated.delta(cursor) }
        #expect(throws: ComponentAdapterError.invalid) { try resumed.publish() }
        let full = try Samples.api([:]) { _, _, _, _ in
            try Samples.response(.array([Samples.row()]), total: 101)
        }
        try resumed.accept(await full.delta(cursor))
        try resumed.publish()
        #expect(resumed.committed?.rows.count == 101 && resumed.committed?.token == "3")
    }
}
