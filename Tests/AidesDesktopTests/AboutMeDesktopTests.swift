import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AboutMeDesktopTests {
    @Test func nameConfirmationFailsClosedUntilLoaded() {
        let blank = TurnSelection(revision: 1)
        let use = PreferredNameUse(workspace: UUID(), device: UUID(), chat: UUID(), revision: 1, ticket: UUID())
        var selected = blank
        selected.preferredName = use
        for review in [NameReview.loading(UUID()), .unavailable] {
            #expect(!review.allows(blank, constrained: false))
            #expect(!review.allows(selected, constrained: true))
        }
        #expect(!NameReview.idle.allows(blank, constrained: true))
        #expect(NameReview.selected(use).allows(selected, constrained: true))
        #expect(!NameReview.selected(use).allows(blank, constrained: true))
        #expect(NameReview.removing.allows(blank, constrained: true))
    }

    @Test func searchAndConflictResolution() {
        for key in ["Preferred name", "time zone", "姓名", "关于我", "时区", "About Me", "称呼"] {
            #expect(SettingsPane.aboutMe.matches(key))
        }
        #expect(!SettingsPane.aboutMe.matches("Orchid"))
        let saved = AboutMeValue("Orchid", revision: 1)
        var draft = AboutMeDraft(.preferredName, record: saved)
        draft.value = "Rose"
        let afterRemoval = draft.retain(after: AboutMeValue(nil, revision: 2))
        let afterReplay = draft.retain(after: saved)
        let afterChange = draft.retain(after: AboutMeValue("Lily", revision: 2))
        #expect(!afterRemoval && !afterReplay && afterChange)
        #expect(draft.changed && draft.value == "Rose" && draft.base.revision == 2)
    }

    @Test func timeZonePreservesCivilDayAndClock() throws {
        let format = ISO8601DateFormatter()
        let device = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(format.date(from: "2027-01-05T00:00:00Z"))
        var draft = ScheduleDraft(now: now, device: device)
        draft.initialize(AboutMeValue("Asia/Tokyo", revision: 5), device: device)
        draft.setTime("09:00")
        let run = try #require(draft.preview(weekday: 4, after: now))
        #expect(format.string(from: run) == "2027-01-06T00:00:00Z")
        let text = AutomationPresentation.timestamp(Int(run.timeIntervalSince1970), zone: "Asia/Tokyo",
                                                  local: device, locale: Locale(identifier: "en_US"))
        #expect(text.contains("Jan 6") && text.contains("Jan 5"))
        draft.initialize(.init(nil, revision: 6), device: device)
        #expect(draft.zoneID == "Asia/Tokyo" && draft.sourceRevision == 5)
        draft.select(device.identifier)
        #expect(draft.hhmm == "09:00" && !draft.fromProfile)
        draft.select("America/New_York")
        draft.setTime("02:30")
        let spring = try #require(format.date(from: "2027-03-14T04:00:00Z"))
        let next = try #require(draft.preview(weekday: 0, after: spring))
        #expect(format.string(from: next) == "2027-03-15T06:30:00Z")
        draft.select("Nowhere/Missing")
        #expect(!draft.ready && draft.preview(weekday: 0) == nil)
        var fresh = ScheduleDraft()
        fresh.initialize(.init(), device: device)
        #expect(fresh.zoneID == device.identifier && !fresh.fromProfile)
    }

    @Test @MainActor func lostGrantCannotRevertToOrdinaryDelivery() async throws {
        let workspace = Workspace(preview: true)
        let id = UUID(), other = UUID()
        var selection = TurnSelection(revision: 1)
        selection.preferredName = PreferredNameUse(workspace: UUID(), device: UUID(), chat: id, revision: 1, ticket: UUID())
        workspace.turnSelections[id] = selection
        #expect(selection.hasChoices && selection.excludesProjectCheck)
        workspace.turnSelections.removeAll()
        #expect(workspace.nameDrafts == [id])
        #expect(workspace.canSendName(in: other, route: nil, attached: false))
        #expect(!workspace.canSendName(in: id, route: nil, attached: false))
        workspace.clearSources(in: id)
        #expect(workspace.canSendName(in: id, route: nil, attached: false))
    }
}
