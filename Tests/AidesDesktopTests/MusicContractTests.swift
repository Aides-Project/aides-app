import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MusicFixture {
    let target = UUID(), workspace = UUID(), area = UUID(), installation = UUID()
    let binding = UUID(), generation = UUID(), origin = UUID()
    var resource = ""

    func call(_ action: String, _ input: [String: ComponentJSON], approved: Bool = true, origin: UUID? = nil,
              generation: UUID? = nil, project: UUID? = nil, caller: String = "view") -> AppleInvocation {
        let mutation = ["createplaylist", "open", "append"].contains(action)
        return AppleInvocation(workspace: workspace, origin: origin ?? self.origin, host: nil,
                               approver: mutation && approved ? self.origin : nil, target: target,
                               area: area, project: project, component: "synthetic", installation: installation,
                               binding: binding, generation: generation ?? self.generation,
                               resource: resource, profile: "apple.music", operation: action,
                               input: .object(input), mutation: mutation, authorization: action == "selectSource", caller: caller)
    }
}

struct MusicContractTests {
    @Test func viewOnlyAndNarrowInputs() throws {
        let fixture = MusicFixture()
        _ = try LibraryMusicOperation(fixture.call("search", ["kind": .string("song"), "query": .string("曲")]))
        _ = try LibraryMusicOperation(fixture.call("createplaylist", ["name": .string("Example")]))
        for action in ["open", "createplaylist", "append"] {
            #expect(throws: AppleFailure.unauthorized) {
                try LibraryMusicOperation(fixture.call(action, [:], approved: false))
            }
        }
        #expect(throws: AppleFailure.unauthorized) {
            try LibraryMusicOperation(fixture.call("list", ["kind": .string("song")], caller: "agent"))
        }
        let bad: [(String, [String: ComponentJSON])] = [
            ("list", ["kind": .string("video")]), ("get", ["id": .string("a"), "offset": .number(0.1)]),
            ("search", ["kind": .string("album"), "query": .string(" ")]),
            ("list", ["kind": .string("song"), "limit": .number(26)]),
            ("get", ["id": .string("a"), "offset": .number(10001)]),
            ("createplaylist", ["name": .string(" a")]), ("createplaylist", ["name": .string("x\ny")]),
            ("createplaylist", ["name": .string(String(repeating: "雪", count: 43))]),
            ("open", ["id": .string("a"), "selectedName": .string("a"), "play": .bool(true)]),
            ("append", ["id": .string("a"), "songID": .string("b")])
        ]
        for (action, input) in bad {
            #expect(throws: AppleFailure.invalid) { try LibraryMusicOperation(fixture.call(action, input)) }
        }
        for unsafe in ["", "..", "../../songs", "id%2Fa", "id?x"] {
            #expect(throws: AppleFailure.invalid) { try LibraryMusicKey(.song, unsafe) }
        }
    }

    @Test func grantAndHandlesRespectDifferentScopes() throws {
        var fixture = MusicFixture()
        fixture.resource = MusicScope.reference(fixture.call("selectSource", [:]), actions: ["get"], authorization: "fake")
        let call = fixture.call("get", [:])
        #expect(MusicScope.permits(call, authorization: "fake"))
        #expect(!MusicScope.permits(call, authorization: "changed"))
        #expect(!MusicScope.permits(fixture.call("get", [:], generation: UUID()), authorization: "fake"))
        #expect(!MusicScope.permits(fixture.call("append", [:]), authorization: "fake"))
        var handles = MusicHandles()
        let key = try LibraryMusicKey(.song, "i.test")
        let handle = handles.issue(key, for: call)
        #expect(!handle.contains(key.id))
        #expect(try handles.resolve(handle, for: call) == key)
        #expect(throws: AppleFailure.conflict) { try handles.resolve(handle, for: fixture.call("get", [:], project: UUID())) }
        #expect(throws: AppleFailure.conflict) { try handles.resolve(handle, for: fixture.call("get", [:], origin: UUID())) }
        #expect(throws: AppleFailure.conflict) { try MusicHandles().resolve(handle, for: call) }
    }
}
