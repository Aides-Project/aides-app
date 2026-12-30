import AidesCore
import Testing
@testable import AidesDesktop

@MainActor
struct ChatFilePickerTests {
    @Test func wholePhotoChoiceCannotReplaceACropOrIdentifierSearch() throws {
        try ChatFilePicker.validatePhoto(region: "", ids: "")
        for (region, ids) in [("10,10,80,60", ""), ("", "AB3,TB2"), ("0,0,10,10", "TB2")] {
            #expect(throws: MaterialSelectionError.self) {
                try ChatFilePicker.validatePhoto(region: region, ids: ids)
            }
        }
    }
}
