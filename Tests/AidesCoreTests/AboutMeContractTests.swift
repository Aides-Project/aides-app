import Foundation
import Testing
@testable import AidesCore

struct AboutMeContractTests {
    @Test func noImplicitOrCombinedPersonalSource() throws {
        var selection = TurnSelection(revision: 3)
        #expect(selection.preferredName == nil)
        selection.preferredName = PreferredNameUse(workspace: UUID(), device: UUID(), chat: UUID(), revision: 4, ticket: UUID())
        #expect(selection.compatibleWithPreferredName)
        #expect(!selection.compatibleWithSelectedOnly)
        #expect(!selection.compatibleWithMessageOnly)
        selection.lookup = true
        #expect(!selection.compatibleWithPreferredName)
        selection.lookup = false
        selection.messageOnly = true
        #expect(!selection.compatibleWithPreferredName)
    }

    @Test func regionIdentifiersOnly() {
        for zone in ["UTC","Asia/Tokyo","America/Los_Angeles"] {
            #expect(AboutMeField.validZone(zone))
        }
        for zone in ["","Mars/Phobos","PST","GMT+7","Asia/Tokyo\n"] {
            #expect(!AboutMeField.validZone(zone))
        }
    }
}
