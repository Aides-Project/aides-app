import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSourceActionsTests {
    private typealias JSON = ComponentJSON

    private func item(_ installation: String, independent: Bool = false) -> JSON {
        let entries = ["search", "playlists"]
        let connectors = Dictionary(uniqueKeysWithValues: entries.map { id -> (String, JSON) in
            var operations: [JSON] = [.object(["connection": .string(id),
                "execution": .object(["adapter": .string("host"), "profile": .object(["id": .string(id)])])])]
            if independent { operations.append(.object(["id": .string("draft")])) }
            return (id, .object(["operations": .array(operations), "connections": .array([.object(["id": .string(id)])])]))
        })
        return .object(["id": .string(installation), "connectors": .object(connectors),
                        "manifest": .object(["connectors": .array([
                            .object(["id": .string("search"), "name": .string("Find videos")]),
                            .object(["id": .string("playlists"), "name": .string("My playlists")])
                        ])])])
    }

    private func client(_ connections: [JSON] = [], status: String = "active") async -> ComponentClient {
        let access = Dictionary(grouping: connections, by: \.fieldID).mapValues { _ in
            JSON.object(["status": .string(status)])
        }
        let catalog = JSON.object(["revision": .number(1), "connections": .array(connections), "accountAccess": .object(access)])
        let result = ComponentClient(area: UUID()) { request in
            #expect(request["action"] == .string("catalog"))
            return catalog
        }
        await result.refresh(force: true)
        return result
    }

    @Test func blockedServiceOffersNeitherSignInNorAnEmptySourcePicker() async {
        let package = item(UUID().uuidString)
        let source = JSON.object(["id": .string("search")])
        #expect(package.sourceTitle(source) == "Find videos")
        let empty = await client()
        for status in [ComponentCapabilityServices.Access.approval, .unknown, .unavailable, .tokenOnly, .connect] {
            let availability = ComponentCapabilityServices(["search": status])
            let actions = ComponentSourceActions(item: package, entry: "search", client: empty,
                                                 canConnect: availability.canConnect(entry: "search"))
            #expect(actions.connect == (status == .connect || status == .tokenOnly))
            #expect(!actions.addSource)
        }
    }

    @Test func sameSourceOnlyAndInactiveConnectionsNeedRecovery() async {
        let installation = UUID().uuidString
        let package = item(installation)
        let account = JSON.object(["id": .string(UUID().uuidString), "entry": .string("search"),
                                   "installation": .string(installation), "declaration": .string("search")])
        let wrongScope = [
            account.updating("entry", .string("playlists")),
            account.updating("installation", .string(UUID().uuidString)),
            account.updating("declaration", .string("playlists"))
        ]
        for row in wrongScope {
            let actions = ComponentSourceActions(item: package, entry: "search", client: await client([row]), canConnect: false)
            #expect(actions.connections.isEmpty)
            #expect(!actions.addSource)
        }
        for status in ["active", "paused", "disconnected", "reauthorizationRequired", "newerHostStatus"] {
            let current = await client([account], status: status)
            let actions = ComponentSourceActions(item: package, entry: "search", client: current, canConnect: true)
            #expect(!actions.connect)
            #expect(actions.connections == [account])
            #expect(actions.addSource == (status == "active"))
            #expect(actions.selectable.contains(account.fieldID) == (status == "active"))
        }
        let duplicate = await client([account, account])
        let ambiguous = ComponentSourceActions(item: package, entry: "search", client: duplicate, canConnect: false)
        #expect(!ambiguous.addSource)
    }

    @Test func approvalLimitsDoNotDisableExistingSourcesOrIndependentActions() async {
        let installation = UUID().uuidString
        let account = JSON.object(["id": .string(UUID().uuidString), "entry": .string("search"),
                                   "installation": .string(installation), "declaration": .string("search")])
        let authorized = ComponentSourceActions(item: item(installation), entry: "search",
                                                client: await client([account]), canConnect: false)
        #expect(authorized.addSource)
        let local = ComponentSourceActions(item: item(installation, independent: true), entry: "search",
                                           client: await client(), canConnect: false)
        #expect(local.addSource)
        #expect(!local.connect)
    }

    @Test func anotherDevicePausingKeepsTheOriginalDraftButBlocksNewEditors() async throws {
        let area = UUID()
        let original = item(UUID().uuidString).updating("memberAreas", .array([.string(area.uuidString)]))
        let entry = try #require(original["manifest"]?.items("connectors").first)
        let paused = original.updating("pausedComponentAreas", .array([.string(area.uuidString)]))
        final class Snapshot { var value: ComponentJSON = .null }
        let state = Snapshot()
        state.value = .object(["workspaceID": .string(UUID().uuidString), "memberships": .bool(true),
                               "componentPause": .number(1), "areaEnabled": .bool(true), "revision": .number(1),
                               "installations": .array([original])])
        let client = ComponentClient(area: area) { _ in state.value }
        await client.refresh(force: true)
        let draft = try #require(ComponentBindingSession(client: client, revision: 1, item: original, entry: entry,
                                                          kind: "connector", existing: nil))
        state.value = state.value.updating("revision", .number(2)).updating("installations", .array([paused]))
        await client.refresh(force: true)
        #expect(draft.isVisible(in: client))
        #expect(draft.revision == 1)
        #expect(client.isPaused(paused))
        #expect(ComponentBindingSession(client: client, revision: 2, item: original, entry: entry,
                                        kind: "connector", existing: nil) == nil)
    }
}
