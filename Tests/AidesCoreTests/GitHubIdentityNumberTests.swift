import AidesCore
import Foundation
import Testing

struct GitHubIdentityNumberTests {
    @Test func exactNumericFieldsAreCheckedBeforeDoubleConversion() throws {
        for number in ["17.00000000000000000001", "17.0", "17e0", "1.7E1", "-17", "-0"] {
            let data = Data(#"{"items":[{"\u0069d": \#(number) }]}"#.utf8)
            _ = try ComponentJSONDocument.decode(data, path: "ordinary")
            #expect(throws: StorageError.self) {
                try ComponentJSONDocument.decode(data, path: "identity", unsignedNumberKeys: ["id"])
            }
        }
        let data = Data(#"{"id": 17 , "score":1.2e-1,"text":"\"id\":-2","enabled":true,"nested":{"id":null}}"#.utf8)
        let value = try ComponentJSONDocument.decode(data, path: "identity", unsignedNumberKeys: ["id"])
        #expect(value["id"]?.intValue == 17)
        #expect(value["enabled"] == .bool(true))
        #expect(value["nested"]?["id"] == .null)
    }
}
