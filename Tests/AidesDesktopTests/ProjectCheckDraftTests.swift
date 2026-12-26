import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectCheckDraftTests {
    @Test func folderTrustIsBoundToTheModePathAndReportChoice() {
        let previous = UUID()
        var draft = ProjectCheckDraft(previous: previous)
        #expect(!draft.dirty && draft.platform == .untrustedMac)
        draft.choose(URL(fileURLWithPath: "/synthetic/one"))
        draft.report(true)
        #expect(draft.dirty && !draft.canReport)
        draft.changePlatform(.trustedMac)
        #expect(!draft.permitsSelection)
        draft.trusted = true
        draft.report(true)
        #expect(draft.canReport && !draft.permitsSelection)
        draft.trusted = true
        #expect(draft.permitsSelection)
        draft.changePlatform(.linux)
        #expect(draft.permitsSelection && !draft.canReport && !draft.trusted)
        draft.changePlatform(.trustedMac)
        draft.report(true)
        draft.trusted = true
        draft.choose(URL(fileURLWithPath: "/synthetic/two"))
        #expect(!draft.canReport && !draft.trusted && draft.platform == .untrustedMac)
        #expect(draft.previous == previous)
    }

    @Test func concurrentChangesOnlyAdvanceAnUntouchedEditor() {
        let initial = UUID(), updated = UUID()
        var draft = ProjectCheckDraft(previous: initial)
        draft.receive(updated)
        #expect(draft.previous == updated)
        draft.changePlatform(.linux)
        draft.receive(nil)
        #expect(draft.previous == updated && draft.dirty)
    }
}
