import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct BindingDepartureTests {
    @Test func preTicketChoicesAreDraftsNotGrants() {
        let initial = BindingDraft(area: UUID(), installation: "I", kind: "connector",
                                   entry: .object(["id": .string("files")]))
        var draft = initial
        var choices = ComponentFileChoices()
        #expect(!draft.hasUnsavedAccess(from: initial, files: choices, remote: true))
        draft.appleTarget = UUID()
        #expect(draft.hasUnsavedAccess(from: initial, files: choices, remote: false))
        let saved = draft
        #expect(!draft.hasUnsavedAccess(from: saved, files: choices, remote: false))
        draft.appleTarget = nil
        #expect(draft.hasUnsavedAccess(from: saved, files: choices, remote: false))
        choices.metricSheet = "工作表"
        #expect(draft.hasUnsavedAccess(from: initial, files: choices, remote: true))
        choices.metricSheet = ""
        choices.metricCell = "A3"
        #expect(draft.hasUnsavedAccess(from: initial, files: choices, remote: true))
        choices.metricCell = ""
        choices.actions.insert("read")
        #expect(draft.hasUnsavedAccess(from: initial, files: choices, remote: true))
        #expect(!choices.changed && draft.value == initial.value && draft.appleTicket == nil)
        choices.actions.remove("read")
        #expect(!draft.hasUnsavedAccess(from: initial, files: choices, remote: true))
    }
}
