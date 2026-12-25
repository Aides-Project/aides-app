#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension CenterEvidenceTests {
    /// Exercise the same item selection, ticket, receipt and second-client
    /// projection used by the desktop. Only the commit on the server is simulated.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CENTER_REGISTRY"] != nil))
    func signedFixtureInstallationAndUpdate() async throws {
        let env = ProcessInfo.processInfo.environment
        let snapshot = URL(fileURLWithPath: try #require(env["AIDES_CENTER_REGISTRY"]))
        let feed = env["AIDES_CENTER_FEED"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let host = try CenterEvidenceHost(snapshot: snapshot, feed: feed)
        let device = try #require(host.workspace.deviceID)
        let center = CenterModel(workspace: host.workspace, client: host.client())
        await center.load()
        let source = try #require(center.client.catalog?["workspaceID"])
        let startingCount = center.installed.count
        for id in ["weather", "calendar"] {
            let original = try #require(center.entries.first { $0.shortID == id })
            var pending: OfficialInstallRequest?
            center.presentReview = { pending = $0 }
            center.open(original)
            center.action(original)
            let target = try #require(pending)
            try #require(target.pin != nil && target.id == id)
            let reviewer = host.client(simulateConfirmationFor: id)
            await reviewer.refresh()
            let before = try #require(reviewer.revision)
            let index = try await reviewer.request("index")
            let review = try OfficialReview(index: index, target: target, device: device,
                                            installations: reviewer.installations, revision: before)
            #expect(review.status == (id == "weather" ? "installable" : "available"))
            let ticket = OfficialInstallTicket(review)
            let row = try await ticket.submit(using: reviewer) { host.workspace.deviceID == device }
            #expect(reviewer.catalog?["workspaceID"] == source)
            #expect(reviewer.revision == before + 1)
            #expect(row["digest"] == original.entry?["digest"])
            #expect(row["manifest"]?["version"] == original.entry?["version"])
            #expect(row["generation"] != original.installation?["generation"])
            if let old = original.installation {
                #expect(row["id"] == old["id"])
                #expect(row["memberAreas"] == old["memberAreas"])
                #expect(row["updatePolicy"] == old["updatePolicy"])
            } else {
                #expect(row["memberAreas"] == .array([]))
            }

            await center.load()
            let observed = try #require(center.installed.first { $0.shortID == id })
            #expect(center.client.catalog?["workspaceID"] == source)
            #expect(observed.installation == row)
            #expect(observed.status == "installed" && !observed.needsUpdate)
            #expect(center.installed.count == startingCount + 1)
            #expect(center.client.catalog?.items("bindings").isEmpty == true)
            #expect(center.client.connections.isEmpty)
            center.action(observed)
            #expect(center.current?.installation == row && center.tab == .manage)
            center.back()
        }
        let writes = host.requests.filter { $0["action"] == .string("install") }
        #expect(writes.compactMap { $0["catalogEntry"]?.fieldID } == ["weather", "calendar"])
        #expect(writes.allSatisfy { $0["workspaceID"] == source && $0["area"] == nil })
    }
}
#endif
