import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DashboardHierarchyTests {
    private let area = UUID()
    private let id = UUID().uuidString

    private func package(joined: Bool = true, paused: Bool = false) -> ComponentJSON {
        .object(["id": .string(id), "generation": .string(UUID().uuidString),
                 "memberAreas": .array(joined ? [.string(area.uuidString)] : []),
                 "pausedComponentAreas": .array(paused ? [.string(area.uuidString)] : [])])
    }

    private func binding(kind: String = "widget", enabled: Bool = false,
                         selected: Bool = false, hidden: Bool = false) -> ComponentJSON {
        .object(["id": .string("daily"), "kind": .string(kind), "name": .string("Daily"),
                 "installation": .string(id), "area": .string(area.uuidString), "version": .number(1),
                 "enabled": .bool(enabled), "configuredEnabled": .bool(selected),
                 "widgetLayout": .object(["hidden": .bool(hidden)])])
    }

    private func state(_ packages: [ComponentJSON], _ bindings: [ComponentJSON] = [],
                       areaEnabled: Bool = true, alwaysOn: Bool = false, layout: Bool = true) async -> DashboardEmptyState {
        let snapshot = ComponentJSON.object([
            "workspaceID": .string(UUID().uuidString), "revision": .number(1),
            "memberships": .bool(true), "areaEnabled": .bool(areaEnabled),
            "widgetRevision": layout ? .number(1) : .null,
            "installations": .array(packages), "bindings": .array(bindings)
        ]).updating(alwaysOn ? "componentsAlwaysOn" : "componentPause", .number(1))
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return snapshot
        }
        await client.refresh()
        #expect(DashboardWidgetAccess.visible(client).isEmpty)
        return DashboardEmptyState.resolve(client)
    }

    @Test func distinguishInstallationMembershipLayoutAndPermission() async {
        #expect(await state([]) == .install)
        #expect(await state([package(joined: false)]) == .join)
        #expect(await state([package().updating("memberAreas", nil)]) == .unverified)
        #expect(await state([package().updating("pausedComponentAreas", .array([.null]))]) == .unverified)
        #expect(await state([package()], areaEnabled: false) == .legacyRestriction)
        #expect(await state([package()]) == .setup)
        #expect(await state([package()], [binding()]) == .disabled(id))
        let hidden = binding(enabled: true, selected: true, hidden: true)
        #expect(await state([package()], [hidden]) == .hidden)
        #expect(await state([package()], [hidden], layout: false) == .layoutUnavailable)
        let access = binding(selected: true, hidden: true)
        #expect(await state([package()], [access]) == .review(id))
        let page = binding(kind: "view", enabled: true, selected: true)
        #expect(await state([package()], [page]) == .open("daily", "Daily"))
    }

    @Test func migratedFeaturesRemainOffWithoutLegacyControls() async {
        let member = package().updating("pausedComponentAreas", nil)
        #expect(await state([member], [binding()], alwaysOn: true) == .disabled(id))
        #expect(await state([member], alwaysOn: true) == .setup)
        #expect(await state([member], [binding(selected: true, hidden: true)], alwaysOn: true) == .review(id))
    }

    @Test func legacyRestrictionsAndProjectOnlyGrantsDoNotPromptRepair() async {
        let paused = package(paused: true)
        let disabled = binding(selected: true)
        #expect(await state([paused], [disabled]) == .legacyRestriction)
        let active = package().updating("id", .string(UUID().uuidString))
        #expect(await state([paused, active], [disabled]) == .setup)
        let project = disabled.updating("projects", .array([.string(UUID().uuidString)]))
        #expect(await state([package()], [project]) == .setup)
    }

    @Test func displayOriginKeepsRepositoryAndShortIdentity() {
        let pkg = package().updating("source", .string("github")).updating("repository", .string("owner/example"))
        #expect(pkg.sourceLabel.contains(id.prefix(8)))
        #expect(pkg.sourceLabel.hasSuffix("\nowner/example"))
        #expect(!pkg.sourceLabel.contains(" · "))
    }
}
