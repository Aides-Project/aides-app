#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetGalleryPlacementTests {
    typealias JSON = ComponentJSON
    typealias Placement = WidgetGalleryPlacement

    /// Synthetic target host. Keep a foreign binding in the input even though
    /// production hosts also trim the directory by Area.
    @MainActor private final class Host {
        let workspace = Workspace(preview: true)
        let host = UUID()
        let target = Area(id: UUID(), name: "Coding", icon: .book, sortOrder: 0)
        let source = Area(id: UUID(), name: "Planning", icon: .book, sortOrder: 1)
        let installation = UUID()
        let foreignID = UUID()
        let bindingID = UUID()
        var generation = UUID()
        var member = true
        var modern = true
        var grants = [JSON]()
        var cards = [JSON]()
        var revision = 0
        var requests = [JSON]()
        var reject = false
        var columns = 4

        init() {
            workspace.deviceID = UUID()
            workspace.state.areas = [target, source]
            grants = [binding(bindingID)]
            cards = [card(bindingID)]
        }

        lazy var client = ComponentClient(area: target.id) { [unowned self] fields in
            let input = JSON.object(fields)
            requests.append(input)
            switch input.text("action") {
            case "catalog": return catalog
            case "widgetLayout":
                guard !reject else { throw ServerError.invalidResponse }
                revision += 1
                columns = try #require(input["columns"]?.intValue)
                cards = input.items("items").map { $0.updating("placeholder", .bool(false)) }
                return .object([
                    "requestID": try #require(input["requestID"]), "area": .string(target.id.uuidString),
                    "areaRevision": .number(Double(revision)), "widgetRevision": .number(Double(revision))
                ])
            default: throw ServerError.invalidResponse
            }
        }

        func binding(_ id: UUID) -> JSON {
            .object([
                "id": .string(id.uuidString), "area": .string(target.id.uuidString), "projects": .array([]),
                "kind": .string("widget"), "entry": .string("events"), "installation": .string(installation.uuidString),
                "name": .string("Events"), "enabled": .bool(true), "configuredEnabled": .bool(true), "version": .number(1)
            ])
        }

        func card(_ id: UUID) -> JSON {
            .object([
                "id": .string(id.uuidString), "generation": .string(generation.uuidString), "version": .number(1),
                "placeholder": .bool(false), "hidden": .bool(true), "name": .string(""), "size": .string("medium")
            ])
        }

        var catalog: JSON {
            let areas = member ? [source, target] : [source]
            let foreign = binding(foreignID).updating("area", .string(source.id.uuidString))
                .updating("name", .string("Foreign account"))
            let manifest = JSON.object([
                "id": .string("sample"), "version": .string("1.0.0"), "name": .string("Sample"),
                "widgets": .array([.object(["id": .string("events"), "name": .string("Events")])])
            ])
            let item = JSON.object([
                "id": .string(installation.uuidString), "generation": .string(generation.uuidString),
                "source": .string("github"), "official": .bool(true), "manifest": manifest,
                "memberAreas": .array(areas.map { .string($0.id.uuidString) })
            ])
            let grid = JSON.object([
                "version": .number(2), "items": .array(cards), "areaRevision": .number(Double(revision)),
                "columns": .number(Double(columns))
            ])
            return JSON.object([
                "workspaceID": .string(host.uuidString), "revision": .number(3), "widgetRevision": .number(Double(revision)),
                "memberships": .bool(true), "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1),
                "activationVersion": .number(1), "featureSwitchVersion": .number(1),
                "installations": .array([item]), "bindings": .array(grants + [foreign])
            ]).updating("widgetGrid", modern ? grid : nil)
        }

        func placement(_ size: WidgetGridSize = .small, local: Bool = false) throws -> Placement {
            let catalog = WidgetGalleryCatalog(workspace: workspace, area: target, client: client)
            let rows = catalog.definitions(installationID: nil, query: "")
            let origin = local ? target.id : source.id
            let definition = try #require(rows.first { $0.area.id == origin })
            return Placement(workspace: workspace, area: target, client: client, definition: definition, size: size)
        }

        func waitForReadback() async throws {
            for _ in 0..<100 where client.widgetLayout.busy {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!client.widgetLayout.busy)
        }
    }

    @Test func crossAreaJoinIsAnExplicitReviewAndNeverPlacesOrEnablesAnything() async throws {
        let host = Host()
        host.member = false
        host.grants = []
        host.cards = []
        await host.client.refresh()
        let remote = try host.placement()
        let review = try #require(remote.choices.first)
        #expect(review.label.contains(host.target.name))
        #expect(remote.perform(review) == .join)
        #expect(!host.client.widgetLayout.busy)
        host.member = true
        await host.client.refresh(force: true)
        #expect(remote.perform(review) == .unavailable)
        let current = try host.placement()
        let choice = try #require(current.choices.first)
        #expect(current.perform(choice) == .configure)
        #expect(host.requests.map { $0.text("action") } == ["catalog", "catalog"])
    }

    @Test func onlyTargetGrantsArePlacedAndAllCopiesReflectTheConfirmedSize() async throws {
        let host = Host()
        await host.client.refresh()
        let remote = try host.placement()
        let local = try host.placement(local: true)
        let other = try host.placement(.large)
        let choice = try #require(remote.choices.first)
        #expect(choice.id == host.bindingID.uuidString)
        #expect(other.perform(choice) == .unavailable)
        #expect(remote.perform(choice) == .add)
        #expect(remote.perform(choice) == .unavailable)
        #expect(local.choices.first?.action == .pending)
        #expect(other.choices.first?.action == .pending)
        try await host.waitForReadback()
        #expect(local.choices.first?.action == .added)
        #expect(remote.choices.first?.action == .added)
        let resize = try #require(other.choices.first)
        #expect(other.perform(resize) == .resize)
        try await host.waitForReadback()
        #expect(other.choices.first?.action == .added)
        #expect(local.choices.first?.action == .resize)
        #expect(host.requests.map { $0.text("action") } == ["catalog", "widgetLayout", "catalog", "widgetLayout", "catalog"])
        for write in host.requests where write.text("action") == "widgetLayout" {
            #expect(write.text("area") == host.target.id.uuidString)
            #expect(write.items("items").map(\.fieldID) == [host.bindingID.uuidString])
            #expect(write["connector"] == nil && write["configuration"] == nil)
            #expect(write.items("items").allSatisfy { $0["entry"] == nil && $0["connection"] == nil })
        }
    }

    @Test func targetSourcesStayDistinctAndStaleChoicesCannotSwitchBindings() async throws {
        let host = Host()
        let second = UUID()
        host.grants.append(host.binding(second))
        host.cards.append(host.card(second))
        host.grants.append(host.binding(UUID()).updating("projects", .array([.string(UUID().uuidString)])))
        await host.client.refresh()
        let remote = try host.placement()
        let choices = remote.choices
        #expect(choices.count == 2)
        #expect(Set(choices.map(\.source)).count == 2)
        #expect(choices.allSatisfy { !$0.source.isEmpty && !$0.source.contains("Foreign") })
        let selected = try #require(choices.first { $0.id == second.uuidString })
        host.grants.removeAll { $0.fieldID == second.uuidString }
        host.cards.removeLast()
        await host.client.refresh(force: true)
        #expect(remote.perform(selected) == .unavailable)
        let retained = try #require(remote.choices.first)
        host.generation = UUID()
        host.cards = [host.card(host.bindingID)]
        await host.client.refresh(force: true)
        #expect(remote.perform(retained) == .unavailable)
        #expect(remote.choices.isEmpty)
        let latest = try host.placement()
        let active = try #require(latest.choices.first)
        host.workspace.state.areas = [host.target]
        #expect(latest.perform(active) == .unavailable)
        #expect(host.requests.allSatisfy { $0.text("action") == "catalog" })
    }

    @Test func revokedDisabledAndStaleGrantsDoNotEnqueueAndLegacyIsReadOnly() async throws {
        let host = Host()
        await host.client.refresh()
        let candidate = try host.placement()
        let original = try #require(candidate.choices.first)
        let binding = host.binding(host.bindingID)
        for blocked in [
            binding.updating("configuredEnabled", .bool(false)),
            binding.updating("enabled", .bool(false)),
            binding.updating("connector", .string(UUID().uuidString))
        ] {
            host.grants = [blocked]
            await host.client.refresh(force: true)
            #expect(candidate.perform(original) == .unavailable)
            #expect(candidate.choices.first?.action == .configure)
        }
        host.grants = [binding]
        host.cards = [host.card(host.bindingID).updating("placeholder", .bool(true))]
        await host.client.refresh(force: true)
        #expect(candidate.choices.first?.action == .configure)
        host.cards = [host.card(host.bindingID).updating("version", .number(2))]
        await host.client.refresh(force: true)
        #expect(candidate.choices.first?.action == .unavailable)
        host.modern = false
        await host.client.refresh(force: true)
        #expect(candidate.choices.isEmpty)
        #expect(host.requests.allSatisfy { $0.text("action") == "catalog" })
    }

    @Test func failedPlacementReleasesReservationAndRemainsRetryable() async throws {
        let host = Host()
        host.reject = true
        await host.client.refresh()
        let candidate = try host.placement()
        let choice = try #require(candidate.choices.first)
        #expect(candidate.perform(choice) == .add)
        try await host.waitForReadback()
        #expect(candidate.choices.first?.action == .add)
        #expect(host.client.widgetLayout.message != nil)
        #expect(host.requests.map { $0.text("action") } == ["catalog", "widgetLayout", "widgetLayoutReceipt", "catalog"])
    }
}
#endif
