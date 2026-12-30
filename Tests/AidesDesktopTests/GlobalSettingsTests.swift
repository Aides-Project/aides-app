import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct GlobalSettingsTests {
    @Test func everySettingsPageAppearsOnceInNavigationOrder() {
        #expect(SettingsGroup.allCases == [.app, .ai, .workspace, .about])
        #expect(SettingsGroup.app.panes == [.general, .appearance])
        #expect(SettingsGroup.ai.panes == [.models, .homeAgent, .usage, .memory, .permissions])
        #expect(SettingsGroup.workspace.panes == [.aboutMe, .server, .devices, .accounts, .archivedChats])
        #expect(SettingsGroup.about.panes == [.application])
        let pages = SettingsGroup.allCases.flatMap(\.panes)
        #expect(Set(pages) == Set(SettingsPane.allCases))
        #expect(pages.count == Set(pages).count)
    }

    @Test func searchesBothLanguagesWithoutChangingTheActiveLocale() {
        let groups = SettingsGroup.allCases.flatMap(\.panes)
        #expect(groups.filter { $0.matches("Time zone & preferences") } == [.aboutMe])
        #expect(groups.filter { $0.matches("时区与偏好") } == [.aboutMe])
        #expect(groups.filter { $0.matches("    MoDeLs ") } == [.models])
        #expect(groups.filter { $0.matches("归档") } == [.archivedChats])
        #expect(groups.filter { $0.matches("计费") } == [.usage])
        #expect(groups.filter { $0.matches("   ") } == groups)
        #expect(groups.filter { $0.matches("Read-only sharing") }.isEmpty)
        for page in groups { #expect(page.matches(page.title)) }
    }

    @Test func unavailableRoutesHaveSafeEntriesAndOfflineServerRemainsReachable() {
        for pane in SettingsPane.allCases {
            for connected in [false, true] {
                for (preview, host) in [(false, false), (true, false), (false, true)] {
                    let result = pane.entry(connected: connected, preview: preview, previewHost: host)
                    #expect(result.isAvailable(connected: connected, preview: preview, previewHost: host))
                    if pane.isAvailable(connected: connected, preview: preview, previewHost: host) {
                        #expect(result == pane)
                    }
                }
            }
        }
        #expect(SettingsPane.server.entry(connected: false, preview: false, previewHost: false) == .server)
        #expect(SettingsPane.models.entry(connected: false, preview: false, previewHost: false) == .server)
        #expect(SettingsPane.server.entry(connected: false, preview: false, previewHost: true) == .general)
        #expect(SettingsPane.accounts.entry(connected: true, preview: true, previewHost: false) == .general)
    }

    @Test func adaptiveColumnsReserveReadingRoomForLongPages() {
        let wide = ManagementLayout(size: CGSize(width: 1160, height: 780), font: 13)
        let narrow = ManagementLayout(size: CGSize(width: 550, height: 300), font: 20)
        for pane in SettingsPane.allCases {
            #expect(pane.contentWidth(narrow) == 550)
            let full = [SettingsPane.models, .accounts, .archivedChats].contains(pane)
            #expect(pane.contentWidth(wide) == (full ? wide.paneWidth : DesktopSurface.formWidth))
        }
    }

    @Test func archivedVisitsKeepTheListAndSkipExpiredDetails() throws {
        var state = AppState()
        var chat = Chat(title: "Notes", role: .task)
        chat.archivedAt = .now
        state.chats = [chat]
        func valid(_ visit: SettingsHistory.Visit) -> Bool { visit.isCurrent(in: state, workspace: nil) }
        var history = SettingsHistory(entry: .archivedChats)
        history.offset = 372
        #expect(history.leave(.archived(chat.id), valid: valid, available: { _ in true }) == true)
        #expect(history.visit.archived == chat.id)
        let list = history.parentTarget(.archivedChats)
        #expect(history.leave(list, valid: valid, available: { _ in true }) == true)
        #expect(history.offset == 372)
        #expect(history.target(.back, valid: valid, available: { _ in true }) == nil)
        let forward = try #require(history.target(.forward, valid: valid, available: { _ in true }))
        state.chats[0].archivedAt = nil
        #expect(history.target(.forward, valid: valid, available: { _ in true }) == nil)
        #expect(history.leave(forward, valid: valid, available: { _ in true }) == false)
        #expect(history.visit.archived == nil)
    }

    @Test func modelAndComponentHandoffsRespectCredentialsAndPendingDrafts() throws {
        var state = AppState()
        let connection = CloudConnection(method: .openAIKey, credentialRevision: 7)
        state.cloudConnections = [connection]
        func valid(_ visit: SettingsHistory.Visit) -> Bool { visit.isCurrent(in: state, workspace: nil) }
        var history = SettingsHistory(entry: .models)
        history.dirty = true
        let edit = SettingsHistory.Departure.model(.replace(connection.id, revision: 7))
        #expect(history.leave(edit, valid: valid, available: { _ in true }) == false)
        #expect(history.pending == edit)
        state.cloudConnections?[0].credentialRevision = 8
        #expect(history.leave(edit, discarding: true, valid: valid, available: { _ in true }) == false)
        #expect(history.visit.model == nil && history.dirty)
        for target in [SettingsHistory.Departure.model(.add), .model(.catalog), .components(nil), .components("calendar")] {
            #expect(history.leave(target, available: { _ in true }) == false)
            #expect(history.pending == target)
            history.pending = nil
        }
        #expect(history.leave(.model(.catalog), discarding: true, available: { _ in true }) == true)
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, available: { _ in true }) == true)
        #expect(history.visit.model == nil && history.pane == .models)
        #expect(history.target(.forward, available: { _ in true }) != nil)
    }

    @Test func replacementLeaseCancelsPendingConsentAndClosesCredentialEntry() {
        let old = WorkspaceRouteLease(workspace: UUID(), device: UUID(), reset: 1, connection: 2)
        let new = WorkspaceRouteLease(workspace: old.workspace, device: old.device, reset: 1, connection: 3)
        var history = SettingsHistory(entry: .models)
        history.dirty = true
        #expect(history.leave(.components("calendar"), available: { _ in true }) == false)
        history.invalidateLease(from: old, to: new)
        #expect(history.pending == nil && history.dirty)
        #expect(history.leave(.model(.add), discarding: true, available: { _ in true }) == true)
        history.dirty = true
        #expect(history.leave(.close, available: { _ in true }) == false)
        history.invalidateLease(from: new, to: old)
        #expect(history.pending == nil && !history.dirty && history.visit.model == nil)
        #expect(history.target(.back, available: { _ in true }) == nil)
    }

    @Test func billingExplainsDistinctLocalAndCloudMethods() {
        let local = WorkspaceUsage.Connection.local(.mlx, available: true)
        let plan = WorkspaceUsage.Connection.cloud(.qwenTokenPlan, enabled: false)
        let key = WorkspaceUsage.Connection.cloud(.openAIKey, enabled: true)
        let subscription = WorkspaceUsage.Connection.cloud(.chatGPTSubscription, enabled: true)
        #expect(Set([local.billing, plan.billing, key.billing, subscription.billing]).count == 4)
        for method in CloudConnectionMethod.allCases {
            let connection = WorkspaceUsage.Connection.cloud(method, enabled: true)
            #expect(!connection.billing.isEmpty)
        }
    }
}
