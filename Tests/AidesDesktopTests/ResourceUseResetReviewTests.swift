import AidesCore
import Testing
@testable import AidesDesktop

struct ResourceUseResetReviewTests {
    @Test func showsOnlyAddedUsesAndCannotApplyToAChangedDraft() throws {
        let uses = ComponentJSON.array([.string("display"), .string("cloudModel")])
        let connector = ComponentJSON.object([
            "operations": .array([.object(["id": .string("list")])]),
            "purposeUses": .object(["list": uses])
        ])
        let draft = ComponentJSON.object([
            "kind": .string("connector"), "operations": .array([.string("list")]),
            "connection": .string("first"), "resources": .array([.string("public"), .string("private")]),
            "dataPurposes": uses, "resourcePurposes": .object(["private": .array([.string("display")]), "public": uses])
        ])
        let selection = try #require(ComponentDataPurposeSelection(connector: connector, draft: draft))
        let review = ResourceUseResetReview(connector: connector, selection: selection)
        #expect(review.added.count == 1)
        #expect(review.added.first?.resource == "private")
        #expect(review.added.first?.uses == [.cloudModel])
        #expect(review.removingLimits(connector: connector, draft: draft) == draft.updating("resourcePurposes", .null))
        let switched = draft.updating("connection", .string("second"))
        #expect(review.removingLimits(connector: connector, draft: switched) == nil)
        #expect(review.removingLimits(connector: connector.updating("purposeUses", nil), draft: draft) == nil)
        #expect(review.removingLimits(connector: connector, draft: selection.revokingAll()) == nil)
    }
}
