import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX02historyTests {
    @Test func strictStateAndPeriodBodies() throws {
        let state = #"{"entity_id":"sensor.office","attributes":{"device_class":"temperature","unit_of_measurement":"°C"}}"#
        let single = try HomeHistory.decode(Data(state.utf8))
        #expect(single["entity_id"] == .string("sensor.office"))
        let period = try HomeHistory.decode(Data(" \n[[\(state)]] \r\n".utf8))
        #expect(period == .array([.array([single])]))
        #expect(try HomeHistory.decode(Data("[]".utf8)) == .array([]))
        for bad in [
            #"{"entity_id":"sensor.a","entity\u005fid":"sensor.b"}"#,
            #"[[{"state":"1","st\u0061te":"2"}]]"#,
            #"[[{"attributes":{"unit":"%","unit":"°C"}}]]"#,
            #"[],"another":[]"#, #"[],"response":[]"#, #"[[{},]]"#,
            "null", "false", "1", "{}", "[{}]", "[[null]]", "[] []", ""
        ] {
            #expect(throws: ComponentAdapterError.invalid) { try HomeHistory.decode(Data(bad.utf8)) }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try HomeHistory.decode(Data("[[],[]]".utf8))
        }
    }

    @Test func wireLimits() throws {
        var atLimit = Data("[]".utf8)
        atLimit.append(Data(repeating:32, count:1_048_574))
        #expect(try HomeHistory.decode(atLimit) == .array([]))
        atLimit.append(32)
        #expect(throws: ComponentAdapterError.limit) { try HomeHistory.decode(atLimit) }
        let tooDeep = String(repeating:"[",count:16) + "{}" + String(repeating:"]",count:16)
        let state = #"{"entity_id":"sensor.office","attributes":\#(tooDeep)}"#
        #expect(throws: ComponentAdapterError.invalid) { try HomeHistory.decode(Data(state.utf8)) }
        let oversized = "[[" + Array(repeating:"{}",count:2049).joined(separator:",") + "]]"
        #expect(throws: ComponentAdapterError.limit) { try HomeHistory.decode(Data(oversized.utf8)) }
    }
}
