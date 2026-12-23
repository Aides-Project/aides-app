import AidesCore
import Testing
@testable import AidesDesktop

struct ContactAddressSelectionTests {
    @Test func pinOnlyOneAddressFromThisPage() throws {
        let first = ComponentJSON.object(["id": .string("one"), "value": .string("first@example.test")])
        let second = ComponentJSON.object(["id": .string("two"), "value": .string("second@example.test")])
        let details = ComponentJSON.object([
            "contact": .object(["id": .string("contact")]), "revision": .string("v"),
            "field": .string("email"), "items": .array([first, second])
        ])
        let pin = try #require(ContactAddressSelection(details: details, selected: second, offset: 20))
        #expect(pin.entry == "two" && pin.expected == "second@example.test" && pin.offset == 20)
        #expect(ContactAddressSelection(details: details, selected: .null, offset: 0) == nil)
        #expect(ContactAddressSelection(details: details, selected: second, offset: -1) == nil)
        let wrong = second.updating("value", first["value"])
        #expect(ContactAddressSelection(details: details, selected: wrong, offset: 20) == nil)
        let repeated = details.updating("items", .array([first, first]))
        #expect(ContactAddressSelection(details: repeated, selected: first, offset: 20) == nil)
        let phones = details.updating("field", .string("phone"))
        #expect(ContactAddressSelection(details: phones, selected: second, offset: 20) == nil)
    }
}
