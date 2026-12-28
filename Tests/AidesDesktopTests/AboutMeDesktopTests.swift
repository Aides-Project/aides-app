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

    @Test func onlyNewMatchingReadbackOfTheEditedFieldResolvesADraft() throws {
        let id = UUID()
        var profile = AboutMe(workspace: id)
        var name = AboutMeDraft(.preferredName, record: profile.preferredName)
        name.value = "  Aurora  "
        profile.scheduleTimeZone = .init("UTC", revision: 4)
        let unchanged = try name.reconcile(profile, workspace: id)
        #expect(unchanged == .unchanged && name.changed)
        profile.preferredName = .init("Aurora", revision: 1)
        #expect(throws: ServerError.self) { try name.reconcile(profile, workspace: UUID()) }
        let matched = try name.reconcile(profile, workspace: id)
        #expect(matched == .matching)

        var zone = AboutMeDraft(.scheduleTimeZone, record: profile.scheduleTimeZone)
        zone.value = "Asia/Kolkata"
        profile.scheduleTimeZone = .init("Asia/Calcutta", revision: 5)
        let alias = try zone.reconcile(profile, workspace: id)
        #expect(alias == .different)
        profile.scheduleTimeZone = .init("Asia/Kolkata", revision: 6)
        let exact = try zone.reconcile(profile, workspace: id)
        #expect(exact == .matching)
    }

    @Test func olderOrContradictoryReadbackCannotResolveAConflict() throws {
        var profile = AboutMe(workspace: UUID())
        profile.preferredName = .init("Willow", revision: 2)
        var draft = AboutMeDraft(.preferredName, record: profile.preferredName)
        draft.value = "Aurora"
        profile.preferredName = .init("Aurora", revision: 2)
        #expect(throws: ServerError.self) { try draft.reconcile(profile, workspace: profile.workspace) }
        profile.preferredName = .init("aurora", revision: 4)
        let conflict = try draft.reconcile(profile, workspace: profile.workspace)
        #expect(conflict == .different)
        profile.preferredName = .init("Aurora", revision: 3)
        #expect(throws: ServerError.self) { try draft.reconcile(profile, workspace: profile.workspace) }
        let kept = draft.retain(after: profile.preferredName)
        #expect(!kept && draft.base.revision == 2 && draft.value == "Aurora")
        profile.preferredName = .init(nil, revision: 5)
        let removed = try draft.reconcile(profile, workspace: profile.workspace)
        #expect(removed == .cleared)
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

    @Test func switchingToRecordPreservesDeviceClockAfterScheduleOverrides() throws {
        let device = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let clock = AutomationDraftClock(zone: device)
        for instant in ["2027-01-06T16:45:00Z", "2027-07-07T15:45:00Z"] {
            let time = try #require(ISO8601DateFormatter().date(from: instant))
            for hasDefault in [false, true] {
                var draft = ScheduleDraft(now: time, device: device)
                draft.initialize(.init(hasDefault ? "Asia/Tokyo" : nil, revision: 5), device: device)
                draft.setTime("02:30")
                func fields(_ trigger: String) -> [String: ComponentJSON]? {
                    clock.ruleFields(trigger: trigger, recordTime: time, schedule: draft, weekday: 4)
                }
                let defaults = try #require(fields("schedule"))
                #expect(defaults["timeZone"] == .string(hasDefault ? "Asia/Tokyo" : device.identifier))
                #expect(defaults["scheduleZoneRevision"] == (hasDefault ? .number(5) : nil))
                draft.select("Europe/London")
                let override = try #require(fields("schedule"))
                #expect(override == ["timeZone": .string("Europe/London"), "schedule": .string("02:30"),
                                     "weekday": .number(4)])
                let record = try #require(fields("record"))
                #expect(record == ["timeZone": .string("America/Los_Angeles"), "time": .string("08:45")])
                #expect(fields("manual") == ["timeZone": .string(device.identifier)])
                #expect(fields("schedule") == override)
                draft.failed = true
                #expect(fields("schedule") == nil && fields("record") == record)
            }
        }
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
