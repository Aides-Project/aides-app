import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ServiceCommandTests {
    private func plan(_ command: ServiceCommand, _ action: String = "read",
                      headers: [String: String] = [:], path: [String] = ["item"]) throws -> ServicePlan {
        try command.prepare(on: ServiceEndpoint(official: "https://origin.test/root"), path: path,
                            action: action, headers: headers)
    }

    @Test func actualMethods() throws {
        for command in [ServiceCommand.post(.object([:])), .patch(.object([:])), .put(Data()), .delete,
                        .mkcol, .move(to: ["x"]), .copy(to: ["x"])] {
            for action in ["read", "refresh"] {
                #expect(throws: ComponentAdapterError.denied) { try plan(command, action) }
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try plan(.patch(.object([:])), "create") }
        #expect(throws: ComponentAdapterError.denied) { try plan(.delete, "update") }
        #expect(throws: ComponentAdapterError.denied) { try plan(.propfind(depth: 2)) }
        #expect(try plan(.propfind(depth: 1)).headers["depth"] == "1")
        #expect(try plan(.post(.object([:])), "create").mutating)
        #expect(try !plan(.get, "update").mutating)
    }

    @Test func headersAndPreconditions() throws {
        for headers in [["Authorization":"user"], ["Host":"other"], ["X-HTTP-Method-Override":"DELETE"],
                        ["Destination":"https://other.test"], ["Range":"x\r\ninjected"],
                        ["If-Match":"*"], ["Accept":"x", "accept":"x"]] {
            #expect(throws: ComponentAdapterError.denied) { try plan(.get, headers: headers) }
        }
        let put = ServiceCommand.put(Data([0,1,2,255]))
        #expect(try plan(put, "create").headers["if-none-match"] == "*")
        #expect(throws: ComponentAdapterError.denied) { try plan(put, "update") }
        #expect(throws: ComponentAdapterError.denied) { try plan(put, "update", headers: ["If-Match":"W/\"abc\""]) }
        #expect(try plan(put, "update", headers: ["If-Match":"\"abc\""]).body == Data([0,1,2,255]))
        let move = try plan(.move(to: ["test% name"]), "update")
        #expect(move.headers["destination"] == "https://origin.test/root/test%25%20name")
        #expect(move.headers["overwrite"] == "F")
        #expect(throws: ServiceTransportError.endpoint) { try plan(.copy(to: [".."]), "create") }
    }

    @Test func onlyFixedReadQueries() throws {
        let variables = CJ.object(["zone":.string("} mutation { foo }")])
        let query: StaticString = "query Zones($zone:String!) { viewer { zones(id:$zone) { name } } }"
        let request = try plan(.graphql(query, variables: variables), path: ["graphql"])
        #expect(request.method == "POST" && !request.mutating)
        let body = try JSONDecoder().decode(CJ.self, from: #require(request.body))
        #expect(body["query"] == .string(query.description))
        #expect(body["variables"] == variables)
        for attack: StaticString in ["mutation {foo}", "query {ok} mutation {foo}", "query {ok} query {other}"] {
            #expect(throws: ComponentAdapterError.denied) {
                try plan(.graphql(attack, variables: variables), path: ["graphql"])
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try plan(.notionQuery(.object([:])), path: ["search"]) }
        let api = try ServiceEndpoint(official: "https://api.notion.com/v1")
        let queryData = ServiceCommand.notionQuery(.object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try queryData.prepare(on: api, path: ["pages"], action: "read", headers: [:])
        }
        #expect(try !queryData.prepare(on: api, path: ["data_sources", "id", "query"],
                                       action: "read", headers: [:]).mutating)
    }
}
