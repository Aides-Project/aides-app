import AidesCore
import Foundation
import Testing

struct ComponentJSONTests {
    @Test func catalogTextDoesNotCoerceOtherTokens() throws {
        let text = #"{"id":"0001","name":"\u4f60好","rows":["true",true,"false",false,"null",null,"1",1,"0",0,"1e2",1e2,"NaN","Infinity",[],{}]}"#
        let value = try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
        #expect(value["id"] == .string("0001"))
        #expect(value["name"] == .string("你好"))
        let expected: [ComponentJSON] = [
            .string("true"), .bool(true), .string("false"), .bool(false), .string("null"), .null,
            .string("1"), .number(1), .string("0"), .number(0), .string("1e2"), .number(100),
            .string("NaN"), .string("Infinity"), .array([]), .object([:])
        ]
        #expect(value["rows"]?.arrayValue == expected)
        let roundTrip = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(ComponentJSON.self, from: roundTrip) == value)
    }

    @Test func preservesDoublePrecisionAndRejectsOverflow() throws {
        let data = Data("[-0.0,0.10000000000000002,9007199254740991]".utf8)
        let value = try JSONDecoder().decode(ComponentJSON.self, from: data)
        let rows = try #require(value.arrayValue)
        guard case let .number(zero) = rows.first else { Issue.record("Expected a number"); return }
        #expect(zero.sign == .minus)
        #expect(rows[1] == .number(0.1.nextUp))
        #expect(rows[2].intValue == 9_007_199_254_740_991)
        for invalid in ["1e9999", "NaN", #"{"rows":[-1e9999]}"#, #""\uD800""#] {
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(ComponentJSON.self, from: Data(invalid.utf8))
            }
        }
    }

    @Test func includesOuterDecoderPathInDepthLimit() throws {
        func nested(_ count: Int) -> Data {
            Data((String(repeating: "[", count: count) + #""true""# + String(repeating: "]", count: count)).utf8)
        }
        let decoder = JSONDecoder()
        _ = try decoder.decode([ComponentJSON].self, from: nested(35))
        #expect(throws: (any Error).self) {
            try decoder.decode([ComponentJSON].self, from: nested(36))
        }
    }
}
