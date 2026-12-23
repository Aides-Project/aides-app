import AidesCore
import Testing
@testable import AidesDesktop

@MainActor
struct RecordRuleGuidanceTests {
    @Test func distinguishesNoScheduledDatesFromExhaustedConsent() {
        let empty = ComponentJSON.object(["trigger":.string("record"),"enabled":.bool(true),"noUpcomingRecords":.bool(true)])
        let exhausted = empty.updating("status",.string("exhausted"))
        #expect(RecordRuleGuidance.message(empty,language:.english)?.contains("extend your schedule") == true)
        #expect(RecordRuleGuidance.message(empty,language:.simplifiedChinese)?.contains("后续没有") == true)
        #expect(RecordRuleGuidance.message(exhausted,language:.english)?.contains("authorize a new one") == true)
        #expect(RecordRuleGuidance.message(exhausted,language:.simplifiedChinese)?.contains("用完") == true)
        for inactive in [empty.updating("enabled",.bool(false)), empty.updating("trigger",.string("schedule")),
                         empty.updating("noUpcomingRecords",nil)] {
            #expect(RecordRuleGuidance.message(inactive,language:.english) == nil)
        }
    }
}
