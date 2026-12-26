import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentBindingEditTests {
    private var draft: BindingDraft {
        BindingDraft(existing: .object([
            "kind": .string("connector"), "entry": .string("rss"), "connection": .string("account-a"),
            "resources": .array([.string("https://example.org/first")]),
            "operations": .array([.string("cached")]), "eligible": .bool(true),
            "dataPurposes": .array([.string("display"), .string("cloudModel")]),
            "resourcePurposes": .object(["https://example.org/first": .array([.string("display")])])
        ]))
    }

    @Test func rollbackRestoresTheOriginalResourceAndOnlyItsOriginalDraftChoices() {
        let old = draft
        var edited = old
        edited.selectRSS("https://example.org/new")
        #expect(edited.value.items("operations").isEmpty)
        #expect(!edited.value.flag("eligible"))
        #expect(edited.value.strings("dataPurposes") == ["display"])
        #expect(edited.value["resourcePurposes"] == .object([:]))
        let reverted = edited.revertResourceEdit(to: old)
        #expect(reverted)
        #expect(edited.value == old.value)
        edited.selectRSS("https://example.org/new")
        #expect(edited.value.items("operations").isEmpty)
        #expect(!edited.value.flag("eligible"))
    }

    @Test func rollbackCannotTransferChoicesAcrossAccountsSessionsOrUnrelatedEdits() {
        let old = draft
        for key in ["connection", "name", "version", "installation"] {
            var edited = old
            edited.selectRSS("")
            edited.value = edited.value.updating(key, .string("changed"))
            let before = edited.value
            let reverted = edited.revertResourceEdit(to: old)
            #expect(!reverted)
            #expect(edited.value == before)
        }
        var second = draft
        second.selectRSS("")
        let restored = second.revertResourceEdit(to: old)
        #expect(!restored)
        #expect(second.value.items("resources").isEmpty)
    }

    @Test func rollbackRestoresPartialTargetEvenBeforeAnIdentifierIsValid() {
        var editing = BindingDraft(area: UUID(), installation: "I", kind: "connector",
                                   entry: .object(["id": .string("vercel")]))
        editing.updateVercelTarget(\.team, to: "team_a")
        editing.updateVercelTarget(\.project, to: "partial")
        let old = editing
        editing.updateVercelTarget(\.team, to: "team_b")
        #expect(editing.vercelTarget?.project == "")
        let restored = editing.revertResourceEdit(to: old)
        #expect(restored)
        #expect(editing.vercelTarget?.team == "team_a")
        #expect(editing.vercelTarget?.project == "partial")
        #expect(editing.value.items("resources").isEmpty)
    }
}
