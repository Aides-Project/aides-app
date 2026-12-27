import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentUpdatePresentationTests {
    @MainActor @Test func updateWarningIdentifiesTheTargetWithoutChangingUserLabels() {
        let name = "Studio · 工作室"
        let warning = ComponentUpdateNotice(hostName: name).message
        #expect(warning.contains(name))
        #expect(warning.contains(ccText("automatically", "自动更新")))
        #expect(warning.contains(ccText("Workspace", "工作区")))
    }

    @Test func versionAndUpdateStatusRemainIndependentEvenWhenTheVersionIsMissing() {
        for status in ["current", "installed", "review", "available", "unavailable", "incompatible", "blocked", "withdrawn"] {
            let notice = ComponentJSON.object(["status": .string(status)])
            let versioned = notice.updating("version", .string("1.2.3"))
            #expect(notice.updateDescription == notice.updateStatusTitle)
            #expect(versioned.updateStatusTitle == notice.updateStatusTitle)
            #expect(versioned.updateDescription == notice.updateStatusTitle + "\n1.2.3")
            #expect(!versioned.updateDescription.contains(" · "))
        }
    }
}
