import Testing
@testable import AidesDesktop

struct HandoffDestinationLabelTests {
    @Test func uniqueDestinationsKeepUserPunctuationWithoutExtraCodes() {
        let name = "Planning · 工作\nMac"
        let result = HandoffDestinationLabel.display(name, id: "123456789", choices: [
            ("123456789", name), ("223456789", "Planning · 工作\nOther Mac")
        ])
        #expect(result == name)
    }

    @Test func duplicatedDestinationsGetDistinguishableCodesEvenWithTheSamePrefix() {
        let name = "Home"
        let different = [("123456781", name), ("223456782", name)]
        #expect(HandoffDestinationLabel.display(name, id: "123456781", choices: different) == "Home (12345678)")
        let same = [("123456781", name), ("123456782", name)]
        #expect(HandoffDestinationLabel.display(name, id: "123456781", choices: same) == "Home (123456781)")
        #expect(HandoffDestinationLabel.display(name, id: "123456782", choices: same) == "Home (123456782)")
    }
}
