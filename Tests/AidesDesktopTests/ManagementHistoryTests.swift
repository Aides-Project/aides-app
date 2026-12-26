import Foundation
import Testing
@testable import AidesDesktop

struct ManagementHistoryTests {
    private struct Page: Hashable {
        let area: UUID
        let installation: UUID
        let kind: String
        let entry: String
    }

    @Test func identitiesOffsetsAndBranchesAreIndependent() throws {
        let area = UUID()
        let first = Page(area: area, installation: UUID(), kind: "view", entry: "calendar")
        let second = Page(area: area, installation: UUID(), kind: "view", entry: first.entry)
        let connector = Page(area: area, installation: first.installation, kind: "connector", entry: first.entry)
        var history = ManagementHistory(entry: first)
        history.offset = 214
        #expect(history.leave(.page(first), available: { _ in true }) == false)
        #expect(history.target(.back, available: { _ in true }) == nil)
        #expect(history.leave(.page(second), available: { _ in true }) == true)
        #expect(history.offset == 0)
        history.offset = 39
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, available: { _ in true }) == true)
        #expect(history.offset == 214)
        let forward = try #require(history.target(.forward, available: { _ in true }))
        #expect(history.leave(forward, available: { _ in true }) == true)
        #expect(history.offset == 39)
        #expect(history.leave(back, available: { _ in true }) == true)
        #expect(history.leave(.page(connector), available: { _ in true }) == true)
        #expect(history.target(.forward, available: { _ in true }) == nil)
        #expect(history.page == connector)
        #expect(history.target(.back, available: { $0 != first }) == nil)
    }

    @Test func interruptedApprovalCannotReplaceOrDiscardAnEdit() {
        var h = ManagementHistory(entry: "editor")
        h.dirty = true
        #expect(h.leave(.page("accounts"), available: { _ in true }) == false)
        #expect(h.leave(.close, available: { _ in true }) == false)
        #expect(h.pending == .page("accounts"))
        h.blocked = true
        #expect(h.pending == nil)
        #expect(h.leave(.close, discarding: true, available: { _ in true }) == false)
        h.blocked = false
        #expect(h.leave(.page("accounts"), available: { _ in true }) == false)
        #expect(h.leave(.page("accounts"), discarding: true, available: { _ in false }) == false)
        #expect(h.pending == nil)
        #expect(h.page == "editor" && h.dirty)
        #expect(h.leave(.close, available: { _ in true }) == false)
        h.pending = nil
        #expect(h.dirty)
        #expect(h.leave(.close, available: { _ in true }) == false)
        #expect(h.leave(.close, discarding: true, available: { _ in true }) == true)
        #expect(!h.dirty)
    }

    @Test func independentWindowsAndAggregatePreferences() {
        var first = SettingsHistory(entry: .memory)
        var second = SettingsHistory(entry: .memory)
        SettingsDraftKey.reduce(value: &first.dirty) { true }
        SettingsDraftKey.reduce(value: &first.dirty) { false }
        #expect(first.leave(.close, available: { _ in true }) == false)
        #expect(first.leave(.account(.init(workspace: UUID(), destination: .connection(UUID()))), available: { _ in true }) == false)
        #expect(first.pending == .close)
        #expect(second.leave(.pane(.appearance), available: { _ in true }) == true)
        #expect(first.pane == .memory && first.dirty)
        SettingsBusyKey.reduce(value: &first.blocked) { true }
        SettingsBusyKey.reduce(value: &first.blocked) { false }
        #expect(first.pending == nil && first.blocked)
        #expect(first.leave(.openArea(UUID(), .dashboard), available: { _ in true }) == false)
        #expect(first.pending == nil)
        #expect(!second.blocked && !second.dirty)
    }
}
