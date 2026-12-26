import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum MiroFixture {
    static let resource = "miro.120.uXjVOabc123="
    static let version = CJ.string(String(repeating: "a", count: 64))
    static func scope(_ op: String = "board", _ fields: [String:CJ] = [:], subject: String = "120:12",
                      caller: String = "view", scopes: Set<String> = ["read","write"],
                      selected: String = resource, display: Bool = true) throws -> MiroScope {
        let settings = CJ.object(["resources":.array([.string(selected)]),
                                  "resourcePurposes":.object([selected:.array(display ? [.string("display")] : [])])])
        let input = CJ.object(fields.merging(["resource":.string(selected)]) { old,_ in old })
        return try MiroScope(op, input: input, selector: selected, settings: settings, caller: caller,
                             scopes: scopes, subject: subject, binding: "first")
    }
    static func row(_ id: String, _ fields: [String:CJ] = [:]) -> CJ {
        .object(["id":.string(id),"version":version,"frame":.string("canvas"),"fromX":.int(10),
                 "fromY":.int(20),"x":.int(50),"y":.int(60)].merging(fields) { _,new in new })
    }
    static func move(_ items: [CJ], scopes: Set<String> = ["read","write"]) throws -> MiroScope {
        try scope("move", ["moves":.array(items),"boardVersion":version], scopes: scopes)
    }
}

struct GroupS05ScopeTests {
    typealias F = MiroFixture

    @Test func identityAndUses() throws {
        #expect(try F.scope(scopes: ["read"]).board == "uXjVOabc123=")
        #expect(throws: ComponentAdapterError.denied) { try F.scope(subject: "12:12") }
        #expect(throws: ComponentAdapterError.denied) { try F.scope(display: false) }
        #expect(throws: ComponentAdapterError.denied) { try F.scope("board", ["resource":.string("miro.120.other")]) }
        for value in ["miro.120.a/1","miro.120.a%2F","miro.120...","miro.120.a?m","miro.0120.id"] {
            #expect(throws: ComponentAdapterError.denied) { try F.scope(selected: value) }
        }
        for caller in ["agent","widget","automation"] {
            #expect(throws: ComponentAdapterError.denied) { try F.scope(caller: caller) }
        }
        #expect(try F.scope("count", ["frame":.string("42")], caller: "widget").team == "120")
        for route in MiroScope.routes {
            #expect(route.uses == [.display] && route.methods == ["oauth"] && route.requiresResource)
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
    }

    @Test func immutableMoves() throws {
        let good = F.row("1")
        #expect(try F.move([good]).moves.count == 1)
        #expect(throws: ComponentAdapterError.denied) { try F.move([good], scopes: ["read"]) }
        let extra = F.row("1", ["parent":.string("2")])
        let nine = (1...9).map { F.row(String($0)) }
        for list in [[], [good,good], nine, [extra], [F.row("0")], [F.row("2",["x":.number(.nan)])],
                     [F.row("2",["x":.int(10),"y":.int(20)])], [F.row("2", ["version":.string("1")])]] {
            #expect(throws: ComponentAdapterError.invalid) { try F.move(list) }
        }
    }
}
