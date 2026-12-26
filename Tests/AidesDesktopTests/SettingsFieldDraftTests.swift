import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct SettingsFieldDraftTests {
    @Test func untouchedValuesTrackChangesAndConflictsRequireExplicitReview() {
        var field = SettingsFieldDraft("")
        field.receive("English")
        #expect(!field.dirty && field.value == "English")
        field.value = "中文"
        field.receive("English")
        #expect(field.dirty && !field.conflict)
        field.receive("Short")
        #expect(field.conflict && field.value == "中文" && field.latest == "Short")
        field.keepDraft()
        field.receive("Short")
        #expect(field.dirty && !field.conflict)
        field.receive("Long")
        #expect(field.conflict)
        field.useLatest()
        #expect(!field.dirty && !field.conflict && field.value == "Long")
    }

    @Test func optionalModelCanBeClearedAndConvergesWithoutFalseConflicts() {
        var field = SettingsFieldDraft<UUID?>(UUID())
        field.value = nil
        field.receive(UUID())
        #expect(field.conflict && field.value == nil)
        field.receive(nil)
        #expect(!field.conflict && !field.dirty)
        field.value = UUID()
        field.receive(UUID())
        field.value = field.latest
        #expect(!field.conflict && !field.dirty)
    }

    @Test func areaCollisionsAreIndependentAndNeverCrossAreas() {
        var area = Area(name: "Work", icon: .book, sortOrder: 0)
        var edit = AreaSettingsView.Fields(area)
        edit.name.value = "计划"
        area.tint = .teal
        edit.receive(.init(area))
        #expect(edit.tint.value == .teal && !edit.conflict && edit.matches(area))
        area.name = "Work 2"
        #expect(!edit.matches(area))
        edit.receive(.init(area))
        #expect(edit.name.value == "计划" && edit.conflict)
        edit.icon.value = .star
        area.icon = .heart
        edit.receive(.init(area))
        edit.name.useLatest()
        #expect(edit.name.value == "Work 2" && edit.icon.conflict && edit.dirty)
        let other = Area(name: "Other", icon: .house, sortOrder: 1)
        edit.receive(.init(other))
        #expect(edit.matches(other) && !edit.dirty && !edit.conflict)
    }
}
