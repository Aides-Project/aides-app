import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthReadProjectionTests {
    private func project(_ text: String, fields: [String] = ["title"], status: Int = 200,
                         type: String = "application/json") throws -> CJ {
        let response = ServiceResponse(status: status, headers: ["content-type": type], body: Data(text.utf8))
        let secret = try HostAccountSecret(access: "fixture-access", refresh: "fixture-refresh")
        return try OAuthReadProjection.decode(response, fields: fields, secret: secret)
    }

    @Test func onlySignedScalars() throws {
        let body = #"""
        {"title":"项目","n":-0.5,"open":true,"extra":[{"name":"private"}],"access_token":"fixture-access"}
        """#
        let result = try project(body, fields: ["title", "n", "open"], type: "Application/JSON; charset=UTF-8")
        #expect(result == .object(["title": .string("项目"), "n": .number(-0.5), "open": .bool(true)]))
        #expect(try project(body, type: #"application/json; charset="utf-8""#) == .object(["title": .string("项目")]))
        #expect(throws: ComponentAdapterError.invalid) { try project(body, fields: ["title", "missing"]) }
        #expect(throws: ComponentAdapterError.invalid) { try project(body, status: 206) }
        #expect(throws: ComponentAdapterError.denied) { try project(body, status: 403) }
        #expect(throws: ComponentAdapterError.unavailable) { try project(body, status: 429) }
        for type in ["", "application/jsonp", "text/html", "application/json; charset=iso-8859-1",
                     "application/json; charset=utf-8; charset=iso-8859-1", "application/json; boundary=other"] {
            #expect(throws: ComponentAdapterError.invalid) { try project(body, type: type) }
        }
    }

    @Test func rejectMalformedAndReflectedResults() throws {
        for body in [#"{"title":"\u202E"}"#, #"{"title":{} }"#, #"{"title":[]}"#, #"{"title":null}"#, #"{"title":9007199254740992}"#,
                     #"{"title":"a","ti\u0074le":"b"}"#, #"{"title":"a",}"#, #"[{"title":"a"}]"#] {
            #expect(throws: ComponentAdapterError.invalid) { try project(body) }
        }
        for body in [#"{"title":"Bearer fixture-access"}"#, #"{"title":"fixture-\u0072efresh"}"#] {
            #expect(throws: ComponentAdapterError.denied) { try project(body) }
        }
    }

    @Test func signedFieldsMatchExactDecodedNames() throws {
        let expected = CJ.object(["Key": .string("allowed")])
        #expect(try project(#"{"\u004Bey":"allowed"}"#, fields: ["Key"]) == expected)
        // The Kelvin sign is canonically equivalent to ASCII K in Swift.
        #expect(throws: ComponentAdapterError.invalid) {
            try project(#"{"\u212Aey":"other"}"#, fields: ["Key"])
        }
    }

    @Test func independentBudgets() throws {
        func fields(_ names: [String], length: Int) throws -> String {
            let values = Dictionary(uniqueKeysWithValues: names.map { ($0, String(repeating: "x", count: length)) })
            return String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
        }
        let names = ["title", "item", "key", "name"]
        #expect(throws: ComponentAdapterError.limit) { try project(fields(["title"], length: 8193)) }
        #expect(throws: ComponentAdapterError.limit) { try project(fields(names, length: 8192), fields: names) }
        #expect(throws: ComponentAdapterError.limit) { try project(fields(["extra"], length: 256 << 10)) }
    }
}
