import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct HomeAgentSyncTests {
    @Test func onlyTheNegotiatedVersionEnablesHomeAndItSurvivesIncrementalUpdates() throws {
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        for version: Int? in [nil, 1, 2] {
            let bootstrap = SyncBootstrap(state: AppState(), cursor: cursor, progress: [], homeAgentVersion: version)
            let data = try AppJSON.encoder().encode(bootstrap)
            if version == nil { #expect(!String(decoding: data, as: UTF8.self).contains("homeAgentVersion")) }
            let sync = WorkspaceSync(try AppJSON.decoder().decode(SyncBootstrap.self, from: data))
            #expect(sync.supportsHomeAgent == (version == 1))
            let page = SyncPage(cursor: cursor, revision: 0, hasMore: false, reset: false, commits: [])
            let merge = try sync.merging(page, into: bootstrap.state)
            #expect(merge.sync.supportsHomeAgent == sync.supportsHomeAgent)
        }
    }
}
