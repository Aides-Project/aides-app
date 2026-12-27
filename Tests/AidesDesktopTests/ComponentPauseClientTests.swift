import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPauseClientTests {
    @MainActor private final class Host {
        let area = UUID(), other = UUID(), installation = UUID()
        let page = UUID(), widget = UUID(), disabled = UUID()
        var workspace = UUID(), generation = UUID()
        var revision = 3
        var paused = false
        var areaEnabled = true
        var alwaysOn = false
        var malformed = false
        var omitMemberProjection = false
        var omitAreaProjection = false
        var migrated = false
        var notice: UUID?
        var failure: (any Error)?
        var unexpected = [String]()

        func client(areaID: UUID? = nil, project: UUID? = nil) -> ComponentClient {
            let target = areaID ?? area
            return ComponentClient(area: target, project: project) { [self] payload in
                let action = payload["action"]?.stringValue ?? ""
                switch action {
                case "catalog":
                    if let failure { throw failure }
                    return snapshot(target)
                case "revision": return .object(["revision": .number(Double(revision))])
                default:
                    unexpected.append(action)
                    throw ServerError.invalidResponse
                }
            }
        }

        private func snapshot(_ target: UUID) -> ComponentJSON {
            let tag = ComponentJSON.string(installation.uuidString)
            let members: [ComponentJSON] = [.string(area.uuidString), .string(other.uuidString)]
            let pauses: ComponentJSON = .array(paused ? [.string(area.uuidString)] : [])
            let row: ComponentJSON = .object([
                "id": tag, "generation": .string(generation.uuidString), "memberAreas": .array(members),
                "manifest": .object(["id": .string("sample"), "name": .string("Field notes")]),
                "pageNames": .object(["view.entries": .object(["chatEntry": .bool(true)])])
            ]).updating("pausedComponentAreas", omitMemberProjection ? nil : malformed ? .array([.null]) : pauses)
                .updating("pauseMigrationNotice", notice.map { .string($0.uuidString) })
            func grant(_ id: UUID, kind: String, name: String, selected: Bool) -> ComponentJSON {
                .object(["id": .string(id.uuidString), "area": .string(target.uuidString),
                         "installation": tag, "entry": .string("entries"), "kind": .string(kind),
                         "name": .string(name), "version": .number(Double(revision)),
                         "configuredEnabled": .bool(selected),
                         // Deliberately stale on legacy hosts. The client must
                         // independently honor both kinds of restriction.
                         "enabled": .bool(selected)])
            }
            return .object([
                "workspaceID": .string(workspace.uuidString), "revision": .number(Double(revision)),
                "memberships": .bool(true), "activationVersion": .number(1), "featureSwitchVersion": .number(1),
                "installations": .array([row]),
                "bindings": .array([
                    grant(page, kind: "view", name: "Daily notes", selected: !migrated),
                    grant(widget, kind: "widget", name: "Pinned note", selected: !migrated),
                    grant(disabled, kind: "view", name: "Hidden note", selected: false)
                ])
            ]).updating(alwaysOn ? "componentsAlwaysOn" : "componentPause", .number(1))
                .updating("areaEnabled", omitAreaProjection ? nil : .bool(areaEnabled))
        }
    }

    @Test func legacyHostRestrictionsVetoStalePagesWithoutAWriteOrRepairCard() async throws {
        let host = Host()
        let client = host.client(), paired = host.client(), other = host.client(areaID: host.other)
        await client.refresh()
        await paired.refresh()
        let page = try #require(client.chatEntries().first)
        let widget = try #require(DashboardWidgetAccess.visible(client).first)
        host.paused = true
        host.revision += 1
        await other.refresh()
        for scoped in [client, paired] {
            await scoped.refresh()
            let row = try #require(scoped.members.first)
            #expect(scoped.areaEnabled && scoped.isPaused(row))
            #expect(!scoped.canUseComponents(for: row))
            #expect(!scoped.permitsActivation(row, intent: .object([:])))
            #expect(scoped.destinations().isEmpty)
            #expect(scoped.chatEntries().isEmpty)
            #expect(DashboardWidgetAccess.visible(scoped).isEmpty)
            #expect(scoped.bindings.filter { $0.flag("configuredEnabled") }.count == 2)
            await #expect(throws: (any Error).self) { try await scoped.pageRequest("page", binding: page) }
            await #expect(throws: (any Error).self) { try await scoped.pageRequest("page", binding: widget) }
        }
        #expect(other.chatEntries().count == 1)
        #expect(DashboardWidgetAccess.visible(other).count == 1)
        host.paused = false
        host.areaEnabled = false
        host.revision += 1
        await client.refresh()
        #expect(!client.areaEnabled && client.destinations().isEmpty)
        #expect(client.chatEntries().isEmpty && DashboardWidgetAccess.visible(client).isEmpty)
        host.areaEnabled = true
        host.revision += 1
        await client.refresh()
        #expect(client.chatEntries().map(\.fieldID) == [host.page.uuidString])
        #expect(client.destinations().count == 1)
        await #expect(throws: (any Error).self) { try await client.pageRequest("page", binding: page) }
        await #expect(throws: (any Error).self) { try await client.pageRequest("page", binding: widget) }
        #expect(host.unexpected.isEmpty)
    }

    @Test func incompleteRestrictionsDoNotOfferAccess() async throws {
        let host = Host()
        for client in [host.client(), host.client(project: UUID())] {
            host.omitAreaProjection = false
            host.malformed = true
            await client.refresh()
            let malformed = try #require(client.members.first)
            #expect(!client.canUseComponents(for: malformed) && client.pages("view").isEmpty)
            host.malformed = false
            host.omitMemberProjection = true
            await client.refresh(force: true)
            let missing = try #require(client.members.first)
            #expect(!client.canUseComponents(for: missing) && client.pages("view").isEmpty)
            host.omitMemberProjection = false
            host.omitAreaProjection = true
            await client.refresh(force: true)
            #expect(!client.areaEnabled && client.pages("view").isEmpty)
        }
        #expect(!ComponentClient.hostUpdateHint.isEmpty)
        #expect(host.unexpected.isEmpty)
    }

    @Test func migratedHostUsesActualGrantsAndShowsNoticeOnlyOnceOnThisDevice() async throws {
        let host = Host()
        let token = UUID()
        host.notice = token
        let client = host.client(), project = host.client(project: UUID())
        await client.refresh()
        let legacy = try #require(client.members.first)
        #expect(client.migrationNotice(for: legacy) == nil)
        let before = client.epoch
        host.alwaysOn = true
        host.migrated = true
        await client.refresh(force: true)
        await project.refresh()
        let current = try #require(client.members.first)
        #expect(client.epoch != before && client.componentsAlwaysOn && !client.hasLegacyPauseProjection)
        #expect(client.canUseComponents(for: current) && client.permitsActivation(current, intent: .object([:])))
        #expect(client.destinations().isEmpty && DashboardWidgetAccess.visible(client).isEmpty)
        #expect(project.migrationNotice(for: current) == nil)
        #expect(client.migrationNotice(for: current) == token)

        let suite = "aides.tests.migration." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        #expect(ComponentMigrationNotice.claim(token, in: store))
        await client.refresh(force: true)
        let reopened = try #require(UserDefaults(suiteName: suite))
        #expect(!ComponentMigrationNotice.claim(token, in: reopened))
        host.notice = UUID()
        host.generation = UUID()
        host.revision += 1
        await client.refresh()
        #expect(client.migrationNotice(for: current) == nil)
        let replacement = try #require(client.members.first)
        let second = try #require(client.migrationNotice(for: replacement))
        #expect(ComponentMigrationNotice.claim(second, in: store))
        #expect(host.unexpected.isEmpty)
    }

    @Test func workspaceAndAccessChangesDiscardPreviousProjection() async throws {
        let host = Host()
        host.alwaysOn = true
        let client = host.client()
        await client.refresh()
        let previous = client.epoch
        host.workspace = UUID()
        await client.refresh(force: true)
        #expect(client.epoch != previous && client.componentsAlwaysOn)
        let failures: [any Error] = [ServerError.response(status: 403, message: "Access denied"),
                                       ServerError.invalidResponse, URLError(.notConnectedToInternet), CancellationError()]
        for error in failures {
            host.failure = error
            await client.refresh(force: true)
            #expect(!client.areaEnabled && client.revision == nil && client.message != nil)
            #expect(client.members.isEmpty && !client.componentsAlwaysOn)
            if error is CancellationError {
                #expect(client.message == L10n.text("Reconnect in Settings → Server to manage components."))
            }
            host.failure = nil
            await client.refresh()
            #expect(client.componentsAlwaysOn && client.message == nil)
        }
        client.invalidate()
        #expect(client.members.isEmpty && !client.areaEnabled)
        #expect(host.unexpected.isEmpty)
    }

    @Test func retiredRequestsNeverReachEitherHost() async throws {
        let host = Host()
        let client = host.client()
        for migrated in [false, true] {
            host.alwaysOn = migrated
            await client.refresh(force: true)
            for action in ["areaEnabled", "componentEnabled"] {
                for enabled in [false, true] {
                    await #expect(throws: (any Error).self) {
                        try await client.change(action, ["enabled": .bool(enabled)], at: host.revision)
                    }
                }
            }
            #expect(client.revision == host.revision && !client.busy)
        }
        #expect(host.unexpected.isEmpty)
    }
}
