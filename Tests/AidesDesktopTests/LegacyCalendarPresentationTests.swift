#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Replay the public fields asserted in LegacyCalendarSyncTests. Keep the
/// same clients alive across catalog changes and never contact a real host.
@MainActor
struct LegacyCalendarPresentationTests {
    private final class Catalog {
        let workspace = UUID()
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        let installation = ComponentJSON.string(UUID().uuidString)
        let connector = ComponentJSON.string(UUID().uuidString)
        let widget = ComponentJSON.string(UUID().uuidString)
        var revision = 1
        var bindings = [ComponentJSON]()
        var datasets = [ComponentJSON]()
        var requests = [String]()

        @MainActor func binding(_ kind: String, id: ComponentJSON) -> ComponentJSON {
            var row: ComponentClient.Payload = [
                "kind": .string(kind), "id": id, "enabled": .bool(true), "configuredEnabled": .bool(true),
                "installation": installation, "area": .string(area.id.uuidString), "projects": .array([]),
                "version": .number(1), "entry": .string(kind == "widget" ? "agenda" : "calendar")
            ]
            if kind == "connector" {
                row["operations"] = .array(["list", "commit", "agenda", "schedule"].map(ComponentJSON.string))
            } else {
                row["connector"] = connector
                row["connectorVersion"] = .number(1)
            }
            return .object(row)
        }

        @MainActor func client(scoped: Bool) -> ComponentClient {
            ComponentClient(area: scoped ? area.id : nil) { [self] payload in
                let action = payload["action"]?.stringValue ?? ""
                requests.append(action)
                switch action {
                case "revision":
                    return .object(["revision": .number(Double(revision)), "widgetRevision": .number(0)])
                case "index": throw URLError(.notConnectedToInternet)
                case "invoke": throw ServerError.response(status: 403, message: "Storage unavailable.")
                case "catalog":
                    let installationRow = ComponentJSON.object([
                        "id": installation, "memberAreas": .array([.string(area.id.uuidString)]),
                        "source": .string("github"), "official": .bool(true),
                        "manifest": .object(["id": .string("calendar"), "name": .string("Calendar"),
                                             "version": .string("1.3.0")])
                    ])
                    return .object([
                        "workspaceID": .string(workspace.uuidString), "memberships": .bool(true),
                        "areaEnabled": .bool(true), "revision": .number(Double(revision)), "widgetRevision": .number(0),
                        "installations": .array([installationRow]), "bindings": .array(scoped ? bindings : []),
                        "datasets": .array(scoped ? datasets : [])
                    ])
                default:
                    Issue.record("Unexpected action while reading the workspace")
                    throw ServerError.invalidResponse
                }
            }
        }
    }

    @Test func unavailableOfficialIndexDoesNotHideWorkspaceInstallationOrMembership() async throws {
        let replay = Catalog()
        let workspace = Workspace(preview: true)
        workspace.state.areas = [replay.area]
        workspace.deviceID = UUID()
        workspace.files.board.profiles = [.init(UUID(), alias: "Peer", enabled: false, description: .init(family: .book))]
        let center = CenterModel(workspace: workspace, client: replay.client(scoped: false))
        await center.load()
        #expect(workspace.files.board.host == nil)
        #expect(replay.requests.contains("index") && center.failure != nil && center.catalog == nil)
        #expect(center.installed.count == 1 && center.installed.first?.shortID == "calendar")
        #expect(center.installed.first?.version == "1.3.0" && center.installed.first?.memberNames == [replay.area.name])
    }

    @Test func missingDataIsNotAnEmptyCalendarAndOnlyAnAreaViewBecomesADestination() async throws {
        let replay = Catalog()
        let source = replay.binding("connector", id: replay.connector)
        let card = replay.binding("widget", id: replay.widget)
        replay.bindings = [source, card]
        let client = replay.client(scoped: true)
        await client.refresh()
        #expect(client.areaEnabled && client.members.map { $0["id"] } == [replay.installation])
        #expect(client.bindings.filter { $0.flag("enabled") }.map { $0.text("kind") } == ["connector", "widget"])
        #expect(client.datasets.isEmpty && client.destinations().isEmpty)
        #expect(client.pageDestination("calendar", from: card) == nil)
        #expect(client.displayPages("widget") == [card])
        #expect(try client.visibleWidget(matching: card) == card)
        await #expect(throws: ServerError.self) {
            try await client.pageRequest("invoke", binding: card, fields: [
                "source": .string("week"), "operation": .string("agenda"), "input": .object([:]), "readOnly": .bool(true)
            ])
        }
        #expect(replay.requests == ["catalog", "invoke"])
        #expect(client.revision == 1 && client.displayPages("widget") == [card] && client.destinations().isEmpty)

        // The peer explicitly granted storage and refreshed the widget. A
        // project-only view still must not appear on the Area dashboard.
        let dataset = ComponentJSON.string(UUID().uuidString)
        replay.datasets = [.object(["id": dataset, "area": .string(replay.area.id.uuidString), "name": .string("Work")])]
        let connected = source.updating("dataset", dataset).updating("version", .number(2))
        let repaired = card.updating("connectorVersion", .number(2)).updating("version", .number(2))
        let view = replay.binding("view", id: .string(UUID().uuidString)).updating("connectorVersion", .number(2))
        let project = view.updating("id", .string(UUID().uuidString)).updating("projects", .array([.string(UUID().uuidString)]))
        replay.revision += 1
        replay.bindings = [connected, repaired, project]
        await client.refresh()
        #expect(client.datasets.count == 1 && client.destinations().isEmpty)
        #expect(client.pageDestination("calendar", from: repaired) == nil)

        replay.revision += 1
        replay.bindings.append(view)
        await client.refresh()
        #expect(client.destinations().map(\.id) == [view.fieldID])
        #expect(client.pageDestination("calendar", from: repaired) == view.fieldID)
        #expect(replay.requests.allSatisfy { ["catalog", "invoke", "revision"].contains($0) })
    }
}
#endif
