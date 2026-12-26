import Foundation
import AidesCore
import Testing
@testable import AidesServer

private actor TrackTape {
    struct Step: Sendable {
        let method: String
        let path: String
        let response: String
        let body: CJ
        init(_ path: String, _ response: String, _ method: String = "GET", _ body: CJ = .null) {
            self.method = method
            self.path = path
            self.response = response
            self.body = body
        }
    }
    var steps: [Step]
    init(_ steps: [Step]) { self.steps = steps }
    func exchange(_ command: ServiceCommand, path:[String]) throws -> ServiceResponse {
        guard let item = steps.first else {
            Issue.record("Unexpected replay")
            throw ComponentAdapterError.invalid
        }
        steps.removeFirst()
        #expect(item.path == path.joined(separator:"/"))
        let body: (String,CJ) = switch command {
        case .post(let data): ("POST", data)
        case .replace(let data): ("PUT", data)
        case .patch(let data): ("PATCH", data)
        case .get: ("GET", .null)
        default: ("unexpected",.null)
        }
        #expect(body.0 == item.method)
        #expect(body.1 == item.body)
        return ServiceResponse(status:200, headers:[:], body:Data(item.response.utf8))
    }
    func done() { #expect(steps.isEmpty) }
    nonisolated func client() throws -> TogglTrack {
        try TogglTrack(scope:TogglScope(subject:"42",selector:"7-8")) { command, path, _ in
            try await self.exchange(command, path:path)
        }
    }
}

struct EcoE08WriteTests {
    private let current = "me/time_entries/current"
    private let path = "workspaces/7/time_entries"
    private let active = EcoE08ReadTests.running
    private let closed = EcoE08ReadTests.closed
    private let stop: CJ = .object(["entry":.string("90")])

    func prepare(_ api: TogglTrack, mode: String, input: CJ) async throws -> CJ {
        let result = try await api.change(mode, input:input, name:"Studio", authority:"a", preview:true)
        var fields = input.objectValue ?? [:]
        let pin: CJ = try #require(result[mode + "Pin"])
        fields["pin"] = pin
        fields["version"] = result["version"]
        return .object(fields)
    }

    @Test func editOnlyTheApprovedFieldAndRecheckRemote() async throws {
        let after = closed.replacingOccurrences(of:"Review",with:"New").replacingOccurrences(of:"123456",with:"123789")
        let get = "me/time_entries/88"
        let tape = TrackTape([.init(get,closed),.init(get,closed),
            .init(path+"/88",after,"PUT",.object(["description":.string("New")])),.init(get,after)])
        let api = try tape.client()
        let input = try await prepare(api, mode:"edit", input:.object(["title":.string("New"),"entry":.string("88")]))
        let receipt = try await api.change("edit", input:input, name:"Studio", authority:"a", preview:false)
        #expect(receipt["description"] == .string("New"))
        #expect(receipt["tags"] == .string("S"))
        await tape.done()
        let stale = TrackTape([.init(get,closed),.init(get,after)])
        let retry = try await prepare(stale.client(), mode:"edit", input:.object(["title":.string("Other"),"entry":.string("88")]))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await stale.client().change("edit", input:retry, name:"Studio", authority:"a", preview:false)
        }
        await stale.done()
    }

    @Test func stopReadbackMissingIsUnknownAndPinCannotReplay() async throws {
        let stopped = active.replacingOccurrences(of:"-1,",with:"0,").replacingOccurrences(of:"21:00:01Z",with:"21:00:02Z")
        let tape = TrackTape([.init(current,active),.init(current,active),
            .init(path+"/90/stop",stopped,"PATCH",.object([:])),.init("me/time_entries/90","null"),.init(current,active)])
        let api = try tape.client()
        let input = try await prepare(api, mode:"stop", input:stop)
        await #expect(throws: ComponentAdapterError.unknown) {
            try await api.change("stop", input:input, name:"Studio", authority:"a", preview:false)
        }
        await #expect(throws: ComponentAdapterError.conflict) {
            try await api.change("stop", input:input, name:"Studio", authority:"a", preview:false)
        }
        await tape.done()
    }

    @Test func manualEntryAcrossMidnightAndDuplicateRefusal() async throws {
        let start = "2026-05-01T23:00:00Z", stop = "2026-05-02T01:00:00Z"
        let fields: CJ = .object(["start":.string(start),"stop":.string(stop),"title":.string("Review"),"tags":.string("S")])
        let body: CJ = .object(["start":.string(start),"stop":.string(stop),"description":.string("Review"),
                                "tags":.array([.string("S")]),"duration":.int(7200),"created_with":.string("Aides"),
                                "workspace_id":.int(7),"project_id":.int(8)])
        let tape = TrackTape([.init("me/time_entries","[]"),.init("me/time_entries","[]"),.init(path,closed,"POST",body),
                              .init("me/time_entries/88",closed),.init("me/time_entries","[\(closed)]")])
        let api = try tape.client()
        let input = try await prepare(api, mode:"manual", input:fields)
        let receipt = try await api.change("manual", input:input, name:"Studio", authority:"a", preview:false)
        #expect(receipt["seconds"] == .int(7200))
        await #expect(throws: ComponentAdapterError.conflict) { try await prepare(api, mode:"manual", input:fields) }
        #expect(throws: ComponentAdapterError.invalid) {
            try TogglChange(mode:"manual",input:.object(["start":.string(start),"stop":.string(start)]),now:.now)
        }
        await tape.done()
    }

    @Test func timerStartedElsewhereNeverStopsIt() async throws {
        let tape = TrackTape([.init(current,"null"),.init(current,active)])
        let api = try tape.client()
        let input = try await prepare(api, mode:"start", input:.object([:]))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await api.change("start", input:input, name:"Studio", authority:"a", preview:false)
        }
        await tape.done()
        let gate = TogglGuard()
        await #expect(throws: ComponentAdapterError.conflict) {
            try await gate.perform(user:42) { try await gate.perform(user:42) { .null } }
        }
        await gate.wait(user:42, seconds:60)
        await #expect(throws: ComponentAdapterError.unavailable) { try await gate.check(user:42) }
        try await gate.check(user:43)
    }
}

/// Independent in-memory Track server for two approved segments. The client
/// must derive both start timestamps itself and never send PATCH to pause.
private actor TrackSegments {
    var row: [String:CJ]?
    var next = 200
    private var verbs = [String]()

    func reply(_ command: ServiceCommand, path: [String]) throws -> ServiceResponse {
        switch command {
        case .get where path == ["me","time_entries","current"]:
            verbs.append("current")
            if row?["duration"]?.intValue != -1 { return ServiceResponse(status:200, headers:[:], body:Data("null".utf8)) }
        case .get where path == ["me","time_entries",String(next)]:
            verbs.append("readback")
        case .post(let body) where path == ["workspaces","7","time_entries"]:
            verbs.append("start")
            #expect(body["workspace_id"] == .int(7) && body["project_id"] == .null)
            #expect(body["duration"] == .int(-1) && body["created_with"] == .string("Aides"))
            #expect(body["stop"] == nil && body["tags"] == .array([.string("focus")]))
            #expect(row?["duration"] != .int(-1))
            next += 1
            row = body.objectValue
            row?["id"] = .int(next)
            row?["user_id"] = .int(42)
            row?["stop"] = .null
            row?["at"] = .string("2026-01-01T09:00:00Z")
        case .patch(let data) where path == ["workspaces","7","time_entries",String(next),"stop"]:
            verbs.append("stop")
            #expect(data == .object([:]))
            let start = try #require(row?["start"]?.stringValue)
            row?["duration"] = .int(0)
            row?["stop"] = .string(start)
            row?["at"] = .string("2026-01-01T09:00:01Z")
        default:
            Issue.record("Unexpected request")
            throw ComponentAdapterError.invalid
        }
        guard let row else { throw ComponentAdapterError.invalid }
        return ServiceResponse(status:200, headers:[:], body:try JSONEncoder().encode(row))
    }

    func validate() {
        #expect(verbs == ["current","current","start","readback","current","current","stop","readback",
                          "current","current","start","readback"])
    }
}

extension EcoE08WriteTests {
    @Test func unassignedTimerStopsAtZeroThenRestartsAsANewSegment() async throws {
        let remote = TrackSegments()
        let api = try TogglTrack(scope:TogglScope(subject:"42",selector:"7-0")) { command, path, _ in
            try await remote.reply(command, path:path)
        }
        let fields: CJ = .object(["title":.string("Draft"),"tags":.string("focus")])
        let first = try await prepare(api, mode:"start", input:fields)
        let active = try await api.change("start", input:first, name:"Studio", authority:"a", preview:false)
        #expect(active["id"] == .string("201"))
        let pause = try await prepare(api, mode:"stop", input:.object(["entry":.string("201")]))
        let closed = try await api.change("stop", input:pause, name:"Studio", authority:"a", preview:false)
        #expect(closed["seconds"] == .int(0) && closed["stop"] == active["start"])
        let second = try await prepare(api, mode:"start", input:fields)
        let resumed = try await api.change("start", input:second, name:"Studio", authority:"a", preview:false)
        #expect(resumed["id"] == .string("202"))
        await remote.validate()
    }

    @Test func rotationAndChangedDraftInvalidateReviewWithoutMutation() async throws {
        for changedBinding in [false,true] {
            let tape = TrackTape([.init(current,"null"),.init(current,"null")])
            let api = try tape.client()
            let draft = try await prepare(api, mode:"start", input:.object(["title":.string("Private")]))
            var edited = draft.objectValue ?? [:]
            if !changedBinding { edited["title"] = .string("Another") }
            let request = CJ.object(edited)
            await #expect(throws: ComponentAdapterError.conflict) {
                try await api.change("start", input:request, name:"Studio", authority:changedBinding ? "b" : "a", preview:false)
            }
            await tape.done()
        }
    }
}
