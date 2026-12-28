import Foundation
import Testing
@testable import AidesDesktop

struct SettingsHistoryTests {
    private func available(_ pane: SettingsPane) -> Bool { true }

    @Test func everyPaneAppearsOnceInItsGroup() {
        #expect(SettingsGroup.app.panes == [.general, .appearance])
        #expect(SettingsGroup.ai.panes == [.models, .homeAgent, .usage, .memory, .permissions])
        #expect(SettingsGroup.workspace.panes == [.aboutMe, .server, .devices, .accounts, .archivedChats])
        #expect(SettingsGroup.about.panes == [.application])
        let panes = SettingsGroup.allCases.flatMap(\.panes)
        #expect(panes == SettingsPane.allCases)
        #expect(Set(panes.map(\.rawValue)).count == panes.count)
        #expect(Set(panes.map(\.icon)).count == panes.count)
        #expect(Set(panes.map(\.title)).count == panes.count)
        #expect(SettingsGroup.about.title == nil)
        #expect(SettingsPane.general.title == L10n.text("General"))
        #expect(SettingsPane.appearance.title == L10n.text("Appearance"))
        #expect(SettingsPane.usage.title == L10n.text("Usage & Billing"))
    }

    @Test func generalAppearanceUsageAndModelsHaveIndependentVisits() throws {
        var history = SettingsHistory(entry: .general)
        for pane in [SettingsPane.appearance, .usage, .models] {
            #expect(history.leave(.pane(pane), available: available) == true)
        }
        history.dirty = true
        let back = try #require(history.target(.back, available: available))
        #expect(history.leave(back, available: available) == false)
        history.pending = nil
        #expect(history.pane == .models)
        #expect(history.target(.back, available: available) == back)
        for pane in [SettingsPane.usage, .appearance, .general] {
            let target = try #require(history.target(.back, available: available))
            #expect(history.leave(target, discarding: true, available: available) == true)
            #expect(history.pane == pane)
        }
        for pane in [SettingsPane.appearance, .usage, .models] {
            let target = try #require(history.target(.forward, available: available))
            #expect(history.leave(target, available: available) == true)
            #expect(history.pane == pane)
        }
        #expect(SettingsPane.usage.isAvailable(connected: false, preview: false, previewHost: false))
        #expect(SettingsPane.usage.isAvailable(connected: true, preview: true, previewHost: false))
        #expect(SettingsPane.usage.isAvailable(connected: true, preview: false, previewHost: true))
        #expect(!SettingsPane.models.isAvailable(connected: true, preview: false, previewHost: true))
    }

    @Test func accountDetailsKeepWorkspaceAndRespectPendingDraft() throws {
        let detail = AccountLocation(workspace: UUID(), destination: .connection(UUID()))
        var history = SettingsHistory(entry: .memory)
        history.dirty = true
        #expect(history.leave(.account(detail), available: available) == false)
        #expect(history.pending == .account(detail))
        #expect(history.leave(.account(detail), discarding: true, available: available) == true)
        #expect(history.pane == .accounts && history.accountLocation == detail)
        #expect(history.leave(.account(detail), available: available) == false)
        #expect(history.leave(.pane(.accounts), available: available) == true)
        #expect(history.accountLocation == nil)
        let back = try #require(history.target(.back, available: available))
        #expect(history.leave(back, available: available) == true)
        #expect(history.accountLocation == detail)
        #expect(history.leave(.close, available: available) == true)
        #expect(history.accountLocation == nil)
        #expect(!SettingsPane.accounts.isAvailable(connected: false, preview: false, previewHost: false))
        #expect(!SettingsPane.accounts.isAvailable(connected: true, preview: true, previewHost: false))
    }

    @Test func accountListReturnRetainsForwardVisitAndDoesNotLoop() throws {
        let detail = AccountLocation(workspace: UUID(), destination: .account(UUID()))
        var history = SettingsHistory(entry: .accounts)
        #expect(history.leave(.account(detail), available: available) == true)
        let list = history.accountsListTarget
        #expect(history.leave(list, available: available) == true)
        #expect(history.target(.back, available: available) == nil)
        let forward = try #require(history.target(.forward, available: available))
        #expect(history.leave(forward, available: available) == true)
        #expect(history.accountLocation == detail)
    }

    @Test func startsAtActualEntryAndClearsOnClose() {
        for entry in [SettingsPane.models, .memory, .server, .devices] {
            var history = SettingsHistory(entry: entry)
            #expect(history.pane == entry)
            #expect(history.target(.back, available: available) == nil)
            #expect(history.leave(.pane(entry), available: available) == false)
            #expect(history.target(.back, available: available) == nil)
            #expect(history.leave(.pane(.appearance), available: available) == true)
            #expect(history.leave(.close, available: available) == true)
            #expect(history.target(.back, available: available) == nil)
            #expect(history.pane == .appearance)
        }
    }

    @Test func backForwardAndBranch() throws {
        var history = SettingsHistory(entry: .models)
        #expect(history.leave(.pane(.appearance), available: available) == true)
        #expect(history.leave(.pane(.application), available: available) == true)
        #expect(history.target(.forward, available: available) == nil)
        for (direction, expected) in [(SettingsHistory.Direction.back, SettingsPane.appearance),
                                      (.forward, .application), (.back, .appearance)] {
            let target = try #require(history.target(direction, available: available))
            #expect(history.leave(target, available: available) == true)
            #expect(history.pane == expected)
        }
        #expect(history.leave(.pane(.archivedChats), available: available) == true)
        #expect(history.target(.forward, available: available) == nil)
        let back = try #require(history.target(.back, available: available))
        #expect(history.leave(back, available: available) == true)
        #expect(history.pane == .appearance)
    }

    @Test func everyDepartureProtectsTheDraftAndPreservesTheCursorOnCancel() throws {
        var history = SettingsHistory(entry: .appearance)
        #expect(history.leave(.pane(.models), available: available) == true)
        #expect(history.leave(.pane(.archivedChats), available: available) == true)
        let backToModels = try #require(history.target(.back, available: available))
        #expect(history.leave(backToModels, available: available) == true)
        let back = try #require(history.target(.back, available: available))
        let forward = try #require(history.target(.forward, available: available))
        history.dirty = true
        for target in [back, forward, .pane(.memory), .close, .openArea(UUID(), .dashboard)] {
            #expect(history.leave(target, available: available) == false)
            #expect(history.pending == target)
            history.pending = nil
            #expect(history.pane == .models)
            #expect(history.dirty)
            #expect(history.target(.back, available: available) == back)
            #expect(history.target(.forward, available: available) == forward)
        }
        #expect(history.leave(forward, available: available) == false)
        let confirmed = try #require(history.pending)
        #expect(history.leave(confirmed, discarding: true, available: available) == true)
        #expect(history.pane == .archivedChats)
        #expect(!history.dirty)
        #expect(history.pending == nil)
    }

    @Test func disconnectedAndPreviewTargetsAreSkippedAndPendingDestinationIsRechecked() throws {
        func offline(_ pane: SettingsPane) -> Bool {
            pane.isAvailable(connected: false, preview: false, previewHost: false)
        }
        func preview(_ pane: SettingsPane) -> Bool {
            pane.isAvailable(connected: true, preview: true, previewHost: false)
        }
        func hostPreview(_ pane: SettingsPane) -> Bool {
            pane.isAvailable(connected: true, preview: false, previewHost: true)
        }
        var history = SettingsHistory(entry: .application)
        #expect(history.leave(.pane(.memory), available: available) == true)
        #expect(history.leave(.pane(.models), available: available) == true)
        #expect(history.leave(.pane(.permissions), available: available) == true)
        let back = try #require(history.target(.back, available: available))
        #expect(history.target(.back, available: preview) == back)
        #expect(history.target(.back, available: hostPreview) == .revisit(1))
        history.dirty = true
        #expect(history.leave(back, available: available) == false)
        #expect(history.leave(back, discarding: true, available: offline) == false)
        #expect(history.dirty)
        #expect(history.pane == .permissions)
        let reachable = try #require(history.target(.back, available: offline))
        #expect(history.leave(reachable, discarding: true, available: offline) == true)
        #expect(history.pane == .application)
        #expect(history.target(.forward, available: offline) == nil)
        #expect(history.target(.forward, available: preview) == back)
        #expect(history.target(.forward, available: available) == .revisit(1))
    }
}
