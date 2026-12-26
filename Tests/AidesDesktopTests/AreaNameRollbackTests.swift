import AidesCore
import Testing
@testable import AidesDesktop

@MainActor
struct AreaNameRollbackTests {
    @Test func revertingWhileAnotherDeviceRenamesTheAreaRespectsTheOriginalDraft() {
        var area = Area(name: "Work", icon: .folder, sortOrder: 0)
        let clean = AreaSettingsView.Fields(area)
        var earlier = clean
        earlier.name.value = "Draft"
        var form = earlier
        form.name.value = "Temporary"
        form.icon.value = .star
        area.name = "Remote"
        area.tint = .mint
        form.receive(.init(area))

        form.revertName(to: earlier)
        #expect(form.name.value == "Draft" && form.name.conflict && form.name.latest == "Remote")
        #expect(form.icon.value == .star && form.tint.value == .mint)

        form.revertName(to: clean)
        #expect(form.name.value == "Remote" && !form.name.dirty && !form.name.conflict)
        #expect(form.icon.value == .star && form.tint.value == .mint)

        let other = Area(name: "Home", icon: .house, sortOrder: 1)
        form.receive(.init(other))
        form.revertName(to: earlier)
        #expect(form.matches(other) && !form.dirty && !form.conflict)
    }
}
