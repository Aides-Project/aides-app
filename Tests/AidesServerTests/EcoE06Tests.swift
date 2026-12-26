import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE06Tests {
    static let file = "AB_12"
    static func page(_ id: String, _ text: String = "Same") -> CJ {
        .object(["objectId":.string(id),"pageType":.string("SLIDE"),
                 "slideProperties":.object(["notesPage":.string("DO NOT RETURN")]),
                 "pageElements":.array([
                    .object(["objectId":.string("box_"+id),"shape":.object([
                        "shapeType":.string("TEXT_BOX"),
                        "text":.object(["textElements":.array([
                            .object(["textRun":.object(["content":.string(text+"\n")])])
                        ])])
                    ])])
                 ])])
    }
    static func deck(_ revision: String = "r1", _ order: [String] = ["p","two","third"]) -> CJ {
        .object(["presentationId":.string(file),"title":.string("Budget"),
                 "revisionId":.string(revision),"slides":.array(order.map { page($0) })])
    }
    static func edit(_ kind: String, _ shape: String = "", _ value: String = "", _ position: Int = 3) -> CJ {
        .object(["kind":.string(kind),"slide":.string("p"),"shape":.string(shape),
                 "value":.string(value),"position":.int(position)])
    }
    @Test func identityOrderAndNotes() throws {
        let deck = try SlidesDeck(Self.deck(), id:Self.file)
        let result = try deck.outline(batch:1)
        #expect(result["slides"]?.list.map { $0["slide"]?.text } == ["p","two","third"])
        #expect(!String(describing:result).contains("DO NOT RETURN"))
        #expect(throws: ComponentAdapterError.self) { try SlidesDeck(Self.deck(), id:"ab_12") }
        #expect(throws: ComponentAdapterError.self) { try SlidesDeck(Self.deck("r",["p","p"]), id:Self.file) }
        #expect(throws: ComponentAdapterError.self) { try deck.selected("notes") }
    }
    @Test func optimisticReviewAndExactTarget() throws {
        let deck = try SlidesDeck(Self.deck(), id:Self.file)
        let input = Self.edit("move")
        let change = try SlidesChange(deck,input:input,scope:"owner")
        #expect(change.requests.first?["updateSlidesPosition"]?["insertionIndex"] == .int(3))
        #expect(change.body["writeControl"]?["requiredRevisionId"] == .string("r1"))
        let review = change.review
        #expect(try SlidesChange(deck,input:input,scope:"other").review != review)
        let moved = try SlidesDeck(Self.deck("r2",["two","third","p"]), id:Self.file)
        #expect(try SlidesChange(moved,input:Self.edit("move","","",1),scope:"owner").review != review)
        #expect(try change.verify(moved)["slide"] == .string("p"))
        #expect(throws: ComponentAdapterError.self) { try change.verify(deck) }
        #expect(throws: ComponentAdapterError.self) {
            try SlidesChange(deck,input:Self.edit("text","box_two","wrong"),scope:"owner")
        }
        let text = try SlidesChange(deck,input:Self.edit("text","box_p","复核📊"),scope:"owner")
        #expect(text.requests.count == 2)
        #expect(text.requests.last?["insertText"]?["objectId"] == .string("box_p"))
        #expect(text.preview["overflowRisk"] == .bool(true))
        #expect(throws: ComponentAdapterError.self) {
            try SlidesChange(deck,input:Self.edit("text","box_p",String(repeating:"x",count:1025)),scope:"owner")
        }
    }
    @Test func channelsAreDisjoint() {
        let routes = EcoE06.routes
        #expect(routes.count == 13)
        for route in routes {
            #expect(route.scopes == ["file"])
            #expect(route.requiresResource == (route.operation != "create"))
            if route.profile == "googleslidesagent" {
                #expect(route.callers == ["agent"])
                #expect(route.uses == [.display,.localModel])
                #expect(!["open","create","export"].contains(route.operation))
            } else {
                #expect(route.callers == ["view"])
                #expect(route.uses == (route.operation == "export" ? [.display,.storage] : [.display]))
            }
        }
    }
}
