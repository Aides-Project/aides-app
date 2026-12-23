import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthReadContractTests {
    @Test func namespaceCannotBeUsedForOtherCallersOrActions() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/OAuthService/connector.json")
        let connector = try ComponentJSONDocument.decode(Data(contentsOf: file), path: "test")
        let read = try #require(connector["operations"]?.list.first)
        #expect(HostContract.permits(read, "view"))
        try HostContract.validate(read, minimum: "0.8.0", path: "test")
        for caller in ["agent", "widget", "automation", "script"] {
            var op = try #require(read.objectValue)
            op["availability"] = .array([.string(caller)])
            #expect(!HostContract.permits(.object(op), caller))
            #expect(throws: StorageError.self) {
                try HostContract.validate(.object(op), minimum: "0.8.0", path: "test")
            }
        }
        for action in ["create", "update", "delete"] {
            var op = try #require(read.objectValue)
            var execution = try #require(read["execution"]?.objectValue)
            execution["action"] = .string(action)
            op["execution"] = .object(execution)
            op["effects"] = .array([.string(action), .string("outbound")])
            #expect(!HostContract.permits(.object(op), "view"))
            #expect(throws: StorageError.self) {
                try HostContract.validate(.object(op), minimum: "0.8.0", path: "test")
            }
        }
    }
}
