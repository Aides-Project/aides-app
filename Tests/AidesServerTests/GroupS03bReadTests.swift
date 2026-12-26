import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension TrelloFixture {
    static let timestamp = "2026-12-23T02:15:00.000Z"
    static let now = Date(timeIntervalSince1970:1_798_000_000)
    static func ref(_ n: Int) -> CJ { .object(["id":.string(id(n))]) }
    static func card(_ n: Int, _ section: Int, _ pos: Double, _ changes: [String:CJ] = [:]) -> CJ {
        let base: [String:CJ] = ["id":.string(id(n)),"name":.string("Card \(n)"),
            "idBoard":.string(id(2)),"idList":.string(id(section)),"shortLink":.string("A9f5kGH0"),
            "pos":.number(pos),"closed":.bool(false),"dueComplete":.bool(false),"due":.string(timestamp),
            "idMembers":.array([.string(id(3)),.string(id(4))]),"dateLastActivity":.string(timestamp),
            "labels":.array([.object(["name":.string("Release")])]),"private":.string("no projection")]
        return .object(base.merging(changes) { _, new in new })
    }
    static let initial = [card(10,5,100),card(11,6,100),card(12,6,200)]
    static func board(_ cards: [CJ] = initial, _ changes: [String:CJ] = [:]) -> CJ {
        let members = [3,4].map { CJ.object(["id":.string(id($0)),"fullName":.string("M\($0)")]) }
        let roles = [3,4].map { CJ.object(["idMember":.string(id($0)),"memberType":.string("normal"),
                                          "deactivated":.bool(false),"unconfirmed":.bool(false)]) }
        let lists = [5,6].map { CJ.object(["id":.string(id($0)),"idBoard":.string(id(2)),
                                          "name":.string("List \($0)"),"closed":.bool(false)]) }
        let base: [String:CJ] = ["id":.string(id(2)),"idOrganization":.string(id(1)),
            "name":.string("Project"),"closed":.bool(false),"lists":.array(lists),"memberships":.array(roles),
            "cards":.array(cards),"members":.array(members),"prefs":.object(["permissionLevel":.string("private")])]
        return .object(base.merging(changes) { _, new in new })
    }
    static func action(_ message: String = "Hello") -> CJ {
        .object(["id":.string(id(55)),"idMemberCreator":.string(id(3)),"type":.string("commentCard"),
                 "date":.string(timestamp),"data":.object(["board":ref(2),"card":ref(10),"text":.string(message)])])
    }
    static func api(_ op: String, _ fields: [String:String] = [:], caller: String = "view",
                    board: CJ = board(), member: Int = 3) throws -> TrelloAPI {
        let scope = try scope(op,fields,caller:caller)
        return TrelloAPI(scope:scope,now:now) { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            switch path {
            case ["1","members","me"]: return ref(member)
            case ["1","boards",id(2)]:
                if !["sections","members"].contains(op) {
                    #expect(query.contains(.init(name:"cards",value:"visible")))
                }
                return board
            case ["1","cards",id(10),"actions"]: return .array([action()])
            case ["1","cards",id(10),"checklists"]:
                let item: CJ = .object(["name":.string("Review"),"state":.string("complete")])
                return .array([.object(["id":.string(id(20)),"idBoard":.string(id(2)),"idCard":.string(id(10)),
                                        "name":.string("Launch"),"checkItems":.array([item])])])
            default: throw ComponentAdapterError.invalid
            }
        }
    }
}

struct GroupS03bReadTests {
    typealias F = TrelloFixture
    @Test func projectionsAndDates() async throws {
        let result = try await F.api("cards",["section":F.id(5),"member":F.id(4),"period":"mine"]).read()
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 1 && rows.first?["memberName"] == .string("M3,M4"))
        #expect(rows.first?["private"] == nil && rows.first?["labels"] == .string("Release"))
        #expect(rows.first?["link"] == .string("https://trello.com/c/A9f5kGH0"))
        let through = ["through":"2026-12-22","zone":"America/Los_Angeles"]
        let widget = try await F.api("cards",through,caller:"widget").read()
        #expect(widget["items"]?.arrayValue?.count == 3)
        #expect(widget["items"]?.arrayValue?.first?["memberName"] == nil)
        let empty = try await F.api("cards",["through":"2026-12-22"]).read()
        #expect(empty["status"] == .string("empty"))
        #expect(!TrelloDate.valid("2026-02-29"))
        #expect(TrelloDate.instant("2026-10-04") == nil)
        let absent = try TrelloCard(F.card(10,5,100,["due":.null]),board:F.id(2))
        #expect(absent.dueKind == "none")
        var hidden = try #require(absent.raw.objectValue)
        hidden.removeValue(forKey:"due")
        #expect(try TrelloCard(.object(hidden),board:F.id(2)).dueKind == "hidden")
    }

    @Test func boundedPagesAndResources() async throws {
        let rows = (100...126).map { F.card($0,5,Double($0)) }
        let first = try await F.api("cards",board:F.board(rows)).read()
        #expect(first["next"] == .string("2") && first["status"] == .string("partial"))
        let second = try await F.api("cards",["page":"2"],board:F.board(rows)).read()
        #expect(second["items"]?.arrayValue?.count == 2 && second["next"] == nil)
        let lists = try await F.api("sections").read()
        #expect(lists["projectVersion"]?.stringValue?.count == 64)
        let people = try await F.api("members").read()
        #expect(people["items"]?.arrayValue?.count == 2)
        let detail = try await F.api("detail",["id":F.id(10)]).read()
        #expect(detail["items"]?.arrayValue?.first?["checklist"] == .string("Launch\n☑ Review"))
        let comments = try await F.api("comments",["id":F.id(10)]).read()
        #expect(comments["items"]?.arrayValue?.first?["title"] == .string("Hello"))
    }

    @Test func foreignMemberBoardOrCard() async throws {
        let foreign = try F.api("cards",member:42)
        await #expect(throws:ComponentAdapterError.denied) { try await foreign.read() }
        for changed: [String:CJ] in [["idOrganization":.string(F.id(40))],["closed":.bool(true)],
                                    ["memberships":.array([])],["id":.string(F.id(32))],
                                    ["cards":.array([F.card(10,5,10,["idBoard":.string(F.id(8))])])]] {
            let api = try F.api("cards",board:F.board(F.initial,changed))
            await #expect(throws:ComponentAdapterError.denied) { try await api.read() }
        }
        let stale = try F.api("detail",["id":F.id(42)])
        await #expect(throws:ComponentAdapterError.conflict) { try await stale.read() }
    }

    @Test func previewNeighborsAndRejectAmbiguousGap() async throws {
        let target = ["id":F.id(10),"section":F.id(6),"after":F.id(11)]
        let preview = try await F.api("placement",target).read()
        let item = try #require(preview["items"]?.arrayValue?.first)
        #expect(item["after"] == .string(F.id(11)) && item["before"] == .string(F.id(12)))
        #expect(item["afterName"] == .string("Card 11") && item["beforeName"] == .string("Card 12"))
        #expect(item["sectionName"] == .string("List 6"))
        let tied = F.board([F.initial[0],F.initial[1],F.card(12,6,100)])
        let conflict = try F.api("placement",target,board:tied)
        await #expect(throws:ComponentAdapterError.conflict) { try await conflict.read() }
    }
}
