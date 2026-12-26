import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupProjectTrelloTests {
    typealias JSON = ComponentJSON
    private let card = String(repeating: "1", count: 24)
    private let anchor = String(repeating: "2", count: 24)
    private let start = String(repeating: "3", count: 24)
    private let end = String(repeating: "4", count: 24)
    private let version = String(repeating: "a", count: 64)
    private var resource: String { "trello." + start + "." + end }
    private var fields: JSON { .object(["resource":.string(resource), "page":.string("1")]) }
    private func result(_ rows: [JSON]) -> JSON {
        .object(["resource":.string(resource),"status":.string("ok"),"items":.array(rows),
                 "visibility":.string("private"),"project":.string("Sprint")])
    }
    private func item(_ id: String, _ list: String) -> JSON {
        .object(["id":.string(id),"section":.string(list),"sectionName":.string(list == start ? "Review" : "Ready"),
                 "title":.string("$state.name"),"version":.string(version),"state":.string("open")])
    }
    private var cards: JSON { result([item(card,start), item(anchor,end)]).updating("status",.string("partial")) }
    private var sections: JSON { result([.object(["id":.string(start),"title":.string("Review")]),
                                         .object(["id":.string(end),"title":.string("Ready")])]) }
    private var placement: JSON {
        item(card,end).updating("previous",.string("$state.name"))
            .updating("after",.string(anchor)).updating("afterName",.string("$state.name"))
            .updating("before",.string("bottom")).updating("beforeName",.string("bottom"))
            .updating("positionVersion",.string(version))
    }

    @Test func nativeSelectionCannotBecomeAnExpression() throws {
        let board = try #require(ProjectTrelloSnapshot(fields: fields, cards: cards, sections: sections))
        let request = try #require(board.placement(card,section:end,after:anchor))
        let move = try #require(board.move(request:request,preview:result([placement])))
        let keys = try #require(move.objectValue).keys
        let template = JSON.object(Dictionary(uniqueKeysWithValues: keys.map { ($0, JSON.string("$state." + $0)) }))
        let action = JSON.object(["id":.string("move"),"operation":.string("move"),"input":template])
        let mapped = try #require(ProjectNativeAction.selected(action,row:move,fields:fields))
        var form = ComponentActionForm(fields:fields)
        let input = try form.begin(mapped,row:move,data:[:])
        #expect(input == move)
        #expect(input.text("previous") == "$state.name")
        #expect(form.fields == fields)
        #expect(form.submittedRow == move)
        #expect(ProjectNativeAction.selected(action,row:move,fields:fields.updating("resource",.string("other"))) == nil)
        #expect(ProjectNativeAction.selected(action,row:move.updating("url",.string("x")),fields:fields) == nil)
        #expect(ProjectNativeAction.selected(action.updating("input",template.updating("before",.string("bottom"))),
                                             row:move,fields:fields) == nil)
        #expect(ProjectNativeAction.reserved(profile:"trello",operation:"move"))
        #expect(ProjectNativeAction.reserved(profile:"jira",operation:"transition"))
        #expect(!ProjectNativeAction.reserved(profile:"asana",operation:"move"))
    }

    @Test func onlyOneBoardAndOneActiveList() throws {
        let board = try #require(ProjectTrelloSnapshot(fields:fields,cards:cards,sections:sections))
        #expect(board.placement(card,section:end,after:"top") != nil)
        #expect(board.placement(anchor,section:end,after:anchor) == nil)
        #expect(board.placement(card,section:start,after:anchor) == nil)
        #expect(board.placement(card,section:card,after:"top") == nil)
        #expect(board.placement(start,section:end,after:"top") == nil)
        #expect(ProjectTrelloSnapshot(fields:fields,cards:cards,sections:sections.updating("resource",.string("other"))) == nil)
        #expect(ProjectTrelloSnapshot(fields:fields,cards:cards,sections:result(Array(sections.items("items").prefix(1)))) == nil)
        #expect(ProjectTrelloSnapshot(fields:fields,cards:result([item(card,start),item(card,start)])) == nil)
        #expect(ProjectTrelloSnapshot(fields:fields,cards:cards.updating("status",.string("offline"))) == nil)
    }

    @Test(arguments: ["resource","visibility","status","many","none","after","afterName","before","beforeName",
                      "section","sectionName","version","previous","positionVersion","id"])
    func previewInvalidation(_ changed: String) throws {
        let board = try #require(ProjectTrelloSnapshot(fields:fields,cards:cards,sections:sections))
        let request = try #require(board.placement(card,section:end,after:anchor))
        var response = result([placement])
        switch changed {
        case "resource","visibility","status": response = response.updating(changed,.string("changed"))
        case "many": response = result([placement,placement])
        case "none": response = result([])
        default: response = result([placement.updating(changed,.string("changed"))])
        }
        #expect(board.move(request:request,preview:response) == nil)
    }

    @Test func explicitTopAndServerVerifiedOrder() throws {
        let board = try #require(ProjectTrelloSnapshot(fields:fields,cards:cards,sections:sections))
        let request = try #require(board.placement(card,section:end,after:"top"))
        let top = placement.updating("after",.string("top")).updating("afterName",.string("top"))
            .updating("before",.string(anchor)).updating("beforeName",.string("$state.name"))
        let move = try #require(board.move(request:request,preview:result([top])))
        let receipt = result([item(card,end)]).updating("verified",.bool(true))
        #expect(board.verified(move,result:receipt))
        #expect(!board.verified(move,result:receipt.updating("verified",nil)))
        #expect(!board.verified(move,result:result([item(card,start)]).updating("verified",.bool(true))))
        #expect(!board.verified(move,result:result([item(anchor,end)]).updating("verified",.bool(true))))
        #expect(!board.verified(move,result:receipt.updating("resource",.string("other"))))
    }
}
