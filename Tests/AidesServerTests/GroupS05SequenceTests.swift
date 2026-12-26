import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS05SequenceTests {
    typealias F = MiroFixture

    private func projected(_ id: String, moved: Bool = false, locked: Bool = false) -> CJ {
        .object(["id":.string(id),"frame":.string("canvas"),"origin":.string("center"),
                 "version":moved ? .string(String(repeating: "b", count: 64)) : F.version,
                 "editable":.bool(true),"locked":.bool(locked),"localX":.int(10),"localY":.int(20),
                 "relativeTo":.string("canvas_center"), "x":.int(moved ? 50 : 10), "y":.int(moved ? 60 : 20)])
    }

    @Test func oneReservationPerApprovedRow() throws {
        let scope = try F.move([F.row("1"),F.row("2")])
        let one = try MiroPatch(scope, index: 0, current: projected("1"))
        let two = try MiroPatch(scope, index: 1, current: projected("2"))
        #expect(one.path == ["v2","boards","uXjVOabc123=","items","1"])
        #expect(one.body == .object(["position":.object(["origin":.string("center"),
                    "relativeTo":.string("canvas_center"),"x":.int(50),"y":.int(60)])]))
        #expect(throws: ComponentAdapterError.denied) { try MiroPatch(scope, index: 2, current: projected("1")) }
        #expect(throws: ComponentAdapterError.conflict) { try MiroPatch(scope, index: 0, current: projected("1", locked: true)) }
        var meter = MiroSequence()
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(two, approved: scope.input) }
        let changed = try F.move([F.row("1", ["x":.int(51)])])
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(one, approved: changed.input) }
        try meter.begin(one, approved: scope.input)
        #expect(throws: ComponentAdapterError.unknown) { try meter.confirm(one, readback: projected("1")) }
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(two, approved: scope.input) }
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(one, approved: scope.input) }
        #expect(throws: ComponentAdapterError.unknown) { try meter.confirm(one, readback: projected("1", moved: true)) }
        #expect(throws: ComponentAdapterError.unknown) { try meter.acknowledge(one, id: .string("2")) }
        try meter.acknowledge(one, id: .string("1"))
        #expect(throws: ComponentAdapterError.unknown) { try meter.acknowledge(one, id: .string("1")) }
        try meter.confirm(one, readback: projected("1", moved: true))
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(one, approved: scope.input) }
        try meter.begin(two, approved: scope.input)
        try meter.acknowledge(two, id: .string("2"))
        try meter.confirm(two, readback: projected("2", moved: true))
        #expect(throws: ComponentAdapterError.denied) { try meter.begin(two, approved: scope.input) }
    }
}
