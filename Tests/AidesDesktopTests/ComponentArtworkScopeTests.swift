import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentArtworkScopeTests {
    private let host = ComponentUpdateHost(workspace: UUID(), device: UUID(), address: "localhost", reset: 1)
    private let package = ComponentJSON.object([
        "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
        "source": .string("github"), "official": .bool(true),
        "repositoryID": .number(2), "ownerID": .number(368857922),
        "manifest": .object(["id": .string("weather")])
    ])

    private func catalog(_ packages: [ComponentJSON]) -> ComponentJSON {
        .object(["revision": .number(7), "workspaceID": .string(host.workspace!.uuidString),
                 "installations": .array(packages)])
    }

    @Test func forksAndDamagedPackagesDoNotStartMediaRequests() async {
        for packages in [[], [package.updating("invalid", .bool(true))],
                         [package.updating("official", .bool(false))], [package.updating("generation", nil)]] {
            let client = ComponentClient(area: UUID()) { payload in
                #expect(payload["action"] == .string("catalog"))
                return catalog(packages)
            }
            await client.refresh()
            #expect(ComponentArtworkRequest(client: client, host: host) == nil)
        }
    }

    @Test func compactViewsRejectUnrelatedIndexesAndInvalidatedClients() async throws {
        for key in ["deviceID", "workspaceID", "revision"] {
            var actions = [String]()
            let client = ComponentClient(area: UUID()) { payload in
                actions.append(payload["action"]?.stringValue ?? "")
                let current = catalog([package])
                if payload["action"] == .string("catalog") { return current }
                return current.updating("deviceID", .string(host.device.uuidString))
                    .updating("centerVersion", .number(1)).updating("entries", .array([]))
                    .updating(key, .string(UUID().uuidString))
            }
            await client.refresh()
            let request = try #require(ComponentArtworkRequest(client: client, host: host))
            let media = CenterMedia(useSeed: false)
            await request.load(client: client, media: media, scale: 2) { nil }
            #expect(actions == ["catalog"])
            await request.load(client: client, media: media, scale: 2) { host }
            #expect(actions == ["catalog", "index"])
            #expect(media.index == nil && !media.loading)
            client.invalidate()
            await request.load(client: client, media: media, scale: 1) { host }
            #expect(actions == ["catalog", "index"])
            #expect(ComponentArtworkRequest(client: client, host: host) == nil)
        }
    }
}
