import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ActivationChoiceTests {
    @Test func missingHistoryIsNotAnEmptyConsent() throws {
        let original = ComponentWorkspace()
        let bytes = try JSONEncoder().encode(original)
        let old = try JSONDecoder().decode(CJ.self, from: bytes)
        #expect(old["activationChoices"] == nil)
        #expect(old["activationReceipts"] == nil)
        let reopened = try JSONDecoder().decode(ComponentWorkspace.self, from: bytes)
        #expect(reopened.activationChoices == nil)
        #expect(!reopened.hasData)
    }

    @Test func detachedChoiceKeepsOnlyEntryIdentityUntilUninstall() throws {
        var state = ServerState()
        let workspace = UUID(), area = UUID(), install = UUID()
        state.workspaceID = workspace
        let row = ComponentBinding(area: area, component: install.uuidString, kind: .connector, entry: "primary")
        state.bindings = [row]
        state.components.settings[row.id] = .object(["connection": .id(UUID()), "private": .string("not retained")])
        state.detach([row.id])
        let bytes = try JSONEncoder().encode(state.components)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("not retained"))
        let reopened = try JSONDecoder().decode(ComponentWorkspace.self, from: bytes)
        let choice = try #require(reopened.activationChoices?.first)
        #expect(choice.matches(workspace, install, area, .connector, "primary"))
        #expect(!choice.matches(workspace, install, area, .view, "primary"))
        #expect(!choice.matches(workspace, install, UUID(), .connector, "primary"))
        #expect(!choice.matches(workspace, UUID(), area, .connector, "primary"))
        #expect(!choice.matches(UUID(), install, area, .connector, "primary"))
        #expect(choice.binding == nil && choice.removed && !choice.enabled)
        #expect(choice.selected.isEmpty && choice.reviewed.isEmpty)
        state.uninstallComponent(install.uuidString)
        #expect(state.components.activationChoices?.isEmpty == true)
    }
}
