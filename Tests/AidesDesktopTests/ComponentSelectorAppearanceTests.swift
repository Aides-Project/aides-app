import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSelectorAppearanceTests {
    @Test func referenceListDisambiguatesTitlesAndDisablesMissingChoices() {
        let reference = ComponentJSON.object(["id": .string("aaaaaaaa-a"), "name": .string("Personal")])
        let second = reference.updating("id", .string("aaaaaaaa-b"))
        let retired = reference.updating("id", .string("retired")).updating("quarantined", .bool(true))
        let choices = ComponentConfiguration.eligible([reference, second, retired], for: .object([:]))
        let options = ComponentConfiguration.referenceOptions(choices, current: retired.fieldID)
        #expect(options.map(\.value) == ["", "retired", "aaaaaaaa-a", "aaaaaaaa-b"])
        #expect(options.filter(\.disabled).map(\.value) == ["retired"])
        #expect(options[2].title != options[3].title)
        #expect(!options[1].title.contains(retired.fieldID))
        #expect(ComponentConfiguration.referenceOptions([], current: "").map(\.value) == [""])
    }

    @Test func devicePickerDoesNotSilentlySelectANewGrantOnTheSameMac() {
        let id = UUID()
        let expired = SystemSelection(device: id, grant: UUID(), cloud: false)
        let current = SystemSelection(device: id, grant: UUID(), cloud: false)
        let options = ComponentSystemPicker.options(choices: [current], target: expired) { _ in "Mac" }
        #expect(options.map(\.value) == ["", expired.selector, current.selector])
        #expect(options.map(\.disabled) == [false, true, false])
        #expect(options[1].title != options[2].title)
        #expect(options[2].title == "Mac")
    }
}
