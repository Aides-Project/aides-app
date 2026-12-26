import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE08ReadTests {
    static let closed = #"{"id":88,"user_id":42,"workspace_id":7,"project_id":8,"description":"Review","tags":["S"],"start":"2026-05-01T23:00:00Z","stop":"2026-05-02T01:00:00Z","duration":7200,"at":"2026-05-02T01:00:01.123456Z","email":"private@example.invalid"}"#
    static let running = #"{"id":90,"user_id":42,"workspace_id":7,"project_id":8,"description":"Other","tags":null,"start":"2026-05-01T21:00:00Z","stop":null,"duration":-1,"at":"2026-05-01T21:00:01Z"}"#
    private let window: CJ = .object(["from":.string("2026-05-01T00:00:00Z"),"until":.string("2026-05-02T00:00:00Z")])
    func client(_ text: String, status: Int = 200, report: Bool = false) throws -> TogglTrack {
        let scope = try TogglScope(subject: "42", selector: "7-8")
        return TogglTrack(scope: scope) { command, path, query in
            if case .get = command {} else { Issue.record("Unexpected mutation") }
            if report {
                #expect(path == ["me","time_entries"])
                #expect(query.map(\.name) == ["start_date","end_date"])
                #expect(query.map(\.value) == ["2026-05-01T00:00:00Z","2026-05-02T00:00:00Z"])
            }
            return ServiceResponse(status: status, headers: [:], body: Data(text.utf8))
        }
    }

    @Test func startBoundedNoDoubleCountingAndNoLeakage() async throws {
        let closed = Self.closed
        let unassigned = closed.replacingOccurrences(of: #""project_id":8"#, with: #""project_id":null"#)
        let api = try client("[\(closed),\(closed),\(Self.running),\(unassigned)]", report: true)
        let summary = try await api.report("summary", input: window, name: "private")
        #expect(summary["closed"] == .int(1))
        #expect(summary["seconds"] == .int(7200))
        #expect(summary["unfinished"] == .int(1))
        #expect(summary["name"] == nil && summary["items"] == nil)
        let csv = try await api.report("compare", input: window, name: "")
        #expect(csv["items"]?.arrayValue?.count == 1)
        #expect(csv["items"]?.arrayValue?.first?.objectValue?.count == 8)
        #expect(csv["items"]?.arrayValue?.first?["email"] == nil)
        let scope = try TogglScope(subject:"42", selector:"7-0")
        let row = try JSONDecoder().decode(CJ.self, from: Data(unassigned.utf8))
        #expect(try scope.contains(row))
        #expect(try !api.scope.contains(row))
    }

    @Test func rejectStaleMalformedAndWrongAccount() async throws {
        for bad in ["+7-0","07-0","7--4","7-1/2","7-00","0-3","7","7-*"] {
            #expect(throws: ComponentAdapterError.invalid) { try TogglScope(subject:"42", selector:bad) }
        }
        for bad in ["2026-02-30T01:00:00Z","2026-01-01","2026-01-01T00:00:00","2026-01-01T00:00:00+20:00"] {
            #expect(throws: ComponentAdapterError.invalid) { try TogglClock.parse(bad, input:true) }
        }
        let other = Self.running.replacingOccurrences(of: #""project_id":8"#, with: #""project_id":9"#)
        let current = try await client(other).current(name: "A")
        #expect(current["status"] == .string("other") && current["description"] == nil)
        let wrong = Self.running.replacingOccurrences(of: "42", with: "43")
        await #expect(throws: ComponentAdapterError.denied) { try await client(wrong).timer() }
        let edited = Self.closed.replacingOccurrences(of: "Review", with:"Different")
        await #expect(throws: ComponentAdapterError.conflict) {
            try await client("[\(Self.closed),\(edited)]").report("summary", input: window, name:"")
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await client("{\"id\":1,\"id\":2}").timer() }
    }

    @Test func failClosedOnLimitsAndAuthErrors() async throws {
        for code in [401,403] {
            await #expect(throws: ComponentAdapterError.denied) { try await client("",status:code).timer() }
        }
        for code in [402,429,503] {
            await #expect(throws: ComponentAdapterError.unavailable) { try await client("",status:code).timer() }
        }
        let empty = try await client("[]").report("history", input: window, name:"")
        #expect(empty["items"] == .array([]))
    }
}
