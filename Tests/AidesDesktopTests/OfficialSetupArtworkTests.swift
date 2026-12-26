import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct OfficialSetupArtworkTests {
    private typealias JSON = ComponentJSON

    @MainActor private final class Connection {
        var offline = false
    }

    @Test(arguments: [false, true])
    func parentRechecksOriginalGenerationWithoutReplayingConfirmation(alreadyInstalled: Bool) async throws {
        let workspace = UUID(), device = UUID(), id = UUID(), generation = UUID()
        let host = ComponentUpdateHost(workspace: workspace, device: device, address: "local", reset: 2)
        let entry = JSON.object(["id": .string("library"), "version": .string("1.0.0"),
                                 "ownerID": .number(368857922), "repositoryID": .number(123),
                                 "repository": .string("Aides-Project/comp-library"),
                                 "digest": .string(String(repeating: "a", count: 64))])
        let row = entry.updating("id", .string(id.uuidString)).updating("manifest", entry)
            .updating("source", .string("github")).updating("official", .bool(true))
            .updating("generation", .string(generation.uuidString))
        let receipt = JSON.object(["installation": .string(id.uuidString), "generation": .string(generation.uuidString),
                                   "status": .string("installed")])
        var rows = alreadyInstalled ? [row] : []
        var revision = 7
        let connection = Connection()
        var actions = [String]()
        func index() -> JSON {
            let selection = rows.isEmpty ? JSON.object(["status": .string("installable")]) : receipt
            return .object(["schemaVersion": .number(1), "registryVersion": .number(2), "centerVersion": .number(1),
                            "workspaceID": .string(workspace.uuidString), "deviceID": .string(device.uuidString),
                            "catalogRevision": .number(4), "cached": .bool(false), "revision": .number(Double(revision)),
                            "entries": .array([entry]), "selections": .object(["library": selection])])
        }
        let client = ComponentClient(area: nil) { payload in
            let action = try #require(payload["action"]?.stringValue)
            actions.append(action)
            switch action {
            case "index": return index()
            case "install":
                revision += 1
                rows = [row]
                return receipt
            case "revision":
                if connection.offline { throw URLError(.notConnectedToInternet) }
                return .object(["revision": .number(Double(revision))])
            case "catalog":
                return .object(["revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                                "memberships": .bool(true), "installations": .array(rows)])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let review = try OfficialReview(index: index(), target: .init(id: "library"), device: device,
                                        installations: client.installations, revision: revision)
        let ticket = OfficialInstallTicket(review)
        if !alreadyInstalled { _ = try await ticket.submit(using: client) { true } }
        let installed = try #require(ComponentSetupTarget(row, device: device, reset: host.reset))
        let media = CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)), useSeed: false)
        defer { media.reset() }
        func request() -> OfficialArtworkRequest? {
            OfficialArtworkRequest(ticket: ticket, installed: installed, client: client, host: host)
        }
        func check() async {
            await OfficialArtworkRequest.revalidate(ticket: ticket, installed: installed, client: client, media: media) { true }
        }
        let original = try #require(request())
        let snapshot = index()
        await media.bind(client: client, catalog: snapshot, locale: "en", preloadDiscovery: false)
        let beforeReplay = actions
        await #expect(throws: OfficialInstallError.self) { try await ticket.submit(using: client) { true } }
        #expect(actions == beforeReplay)
        actions.removeAll()
        await check()
        #expect(request() == original)
        #expect(media.isBound(to: client, catalog: snapshot, locale: "en"))
        #expect(actions == ["revision"])

        // A different Area changed. Keep this target, but use the new catalog for artwork.
        revision += 1
        await check()
        let refreshed = try #require(request())
        #expect(refreshed != original)
        #expect(!media.isBound(to: client, catalog: snapshot, locale: "en"))
        let next = index()
        await media.bind(client: client, catalog: next, locale: "en", preloadDiscovery: false)
        #expect(media.isBound(to: client, catalog: next, locale: "en"))

        for invalid in [[row.updating("generation", .string(UUID().uuidString))], [],
                        [row.updating("official", .bool(false))], [row.updating("digest", nil)]] {
            rows = invalid
            revision += 1
            await check()
            #expect(request() == nil)
            #expect(!media.isBound(to: client, catalog: next, locale: "en"))
        }
        rows = [row]
        revision += 1
        await check()
        #expect(request() != nil)
        connection.offline = true
        await check()
        #expect(request() == nil)
        #expect(actions == ["revision"] + Array(repeating: ["revision", "catalog"], count: 6).flatMap { $0 } + ["revision"])
        #expect(ticket.verifiedReceipt == (alreadyInstalled ? nil : receipt))
        #expect(!actions.contains("install"))
    }
}
