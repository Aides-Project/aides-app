import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class SyntheticMusic: MusicLibraryService {
    var access: AppleAccess = .notDetermined
    var musicVersion: String? = "1.0"
    var grants = true
    var authorizationCount = 0
    var requests = 0
    var writes = 0
    var opened: URL?
    var user = "simulated"
    var cloud = true
    var editable = true
    var isPublic = false
    var delayed = false
    var changeArtistAfterAppend = false
    var drop = false
    var revokeAfterRead = false
    var revokeAfterWrite = false
    var changePlaylistWhenResolvingSong = false
    var title = "Example"
    var tracks = ["i.one", "i.two"]
    var childLimits: [Int] = []

    func authorize() async {
        authorizationCount += 1
        access = grants ? .authorized : .denied
    }

    func credentials() async throws -> LibraryMusicAccess {
        try LibraryMusicAccess(developer: "test", user: user, subscribed: true, cloud: cloud)
    }

    func locate(_ detail: URL) async throws { opened = detail }

    func send(_ endpoint: MusicEndpoint, using authorization: LibraryMusicAccess) async throws -> Data {
        requests += 1
        guard authorization.user == user else { throw AppleFailure.revoked }
        defer { if revokeAfterRead { access = .denied } }
        func row(_ kind: LibraryMusicKind, _ id: String) -> ComponentJSON {
            var attributes: [String: ComponentJSON] = [
                "name": .string(kind == .playlist ? title : "Example " + kind.rawValue),
                "artistName": .string(changeArtistAfterAppend && writes > 0 && kind == .song ? "Changed" : "Artist")
            ]
            if kind == .playlist {
                attributes["canEdit"] = .bool(editable)
                attributes["isPublic"] = .bool(isPublic)
            }
            return .object(["id": .string(id), "type": .string(kind.type), "attributes": .object(attributes)])
        }
        var result: [String: ComponentJSON]
        switch endpoint {
        case let .browse(kind, query, _):
            result = ["data": .array([row(kind, "test." + kind.rawValue)])]
            if query != nil { result = ["results": .object([kind.type: .object(result)])] }
        case let .children(key, window):
            childLimits.append(window.limit)
            let rows = tracks.dropFirst(window.offset).prefix(window.limit).map {
                row(key.kind == .artist ? .album : .song, $0)
            }
            result = ["data": .array(rows)]
            if window.offset + rows.count < tracks.count { result["next"] = .string("ignored") }
        case let .item(key):
            if changePlaylistWhenResolvingSong && key.kind == .song { tracks.append("i.other") }
            result = ["data": .array([row(key.kind, key.id)])]
        case .catalog:
            return Data(#"{"data":[{"id":"20","type":"songs","attributes":{"url":"https://music.apple.com/us/album/example/10?i=20","name":"Example song"}}]}"#.utf8)
        case let .create(name):
            writes += 1
            title = name
            tracks = []
            result = ["data": .array([row(.playlist, "test.playlist")])]
        case let .append(_, song):
            writes += 1
            if !delayed { tracks.append(song.id) }
            result = [:]
        }
        if revokeAfterWrite && endpoint.expectedStatus != 200 { access = .denied }
        if drop && endpoint.expectedStatus != 200 { throw URLError(.networkConnectionLost) }
        return try JSONEncoder().encode(ComponentJSON.object(result))
    }
}

@MainActor
private final class MusicHarness {
    let service = SyntheticMusic()
    lazy var adapter = AppleMusicAdapter(service: service)
    lazy var registry = AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
    var fixture = MusicFixture()

    func invoke(_ call: AppleInvocation) async -> AppleResult {
        await registry.invoke(call, workspace: fixture.workspace, device: fixture.target,
                              expires: .now.addingTimeInterval(60), lease: {})
    }

    func operation(_ action: String, _ fields: [String: ComponentJSON]) async throws -> ComponentJSON {
        let response = await invoke(fixture.call(action, fields))
        guard let value = response.value else { throw response.failure ?? AppleFailure.invalid }
        return value
    }

    func bind(_ actions: [String] = LibraryMusicOperation.operations) async throws {
        fixture.resource = ""
        let source = try await operation("selectSource", ["actions": .array(actions.map(ComponentJSON.string))])
        fixture.resource = try #require(source["resourceID"]?.stringValue)
        #expect(source["label"] == .string("Apple Music"))
        #expect(!fixture.resource.contains(service.user))
    }

    func first(_ kind: String) async throws -> ComponentJSON {
        let list = try await operation("list", ["kind": .string(kind)])
        return try #require(list["items"]?.arrayValue?.first)
    }

    func appendFields() async throws -> [String: ComponentJSON] {
        let list = try await first("playlist")
        let song = try await first("song")
        let details = try await operation("get", ["id": try #require(list["id"])])
        #expect(details["item"]?["id"] == list["id"])
        return try [
            "id": #require(list["id"]), "selectedName": #require(list["name"]),
            "revision": #require(details["revision"]), "isPublic": #require(list["isPublic"]),
            "songID": #require(song["id"]), "songName": #require(song["name"]), "artist": #require(song["artist"])
        ]
    }
}

@MainActor
struct AppleMusicAdapterTests {
    @Test func explicitSelectionOnlyAndNoFallback() async throws {
        let h = MusicHarness()
        let report = await h.adapter.status()
        #expect(report.access == .notDetermined)
        #expect(h.service.authorizationCount == 0 && h.service.requests == 0)
        h.service.grants = false
        await #expect(throws: AppleFailure.unauthorized) { try await h.bind() }
        #expect(h.service.authorizationCount == 1)
        h.service.access = .authorized
        h.service.cloud = false
        await #expect(throws: AppleFailure.unavailable) { try await h.bind() }
        h.service.cloud = true
        h.service.musicVersion = nil
        #expect(!(await h.adapter.status()).operations.contains("open"))
        try await h.bind(["list"])
        await #expect(throws: AppleFailure.revoked) {
            try await h.operation("createplaylist", ["name": .string("Example")])
        }
        h.service.user = "other"
        await #expect(throws: AppleFailure.revoked) { try await h.first("song") }
        #expect(h.service.requests == 0)
    }

    @Test func detailNavigationSearchAndDisconnect() async throws {
        let h = MusicHarness()
        try await h.bind()
        let list = try await h.operation("search", ["kind": .string("artist"), "query": .string("例")])
        let artist = try #require(list["items"]?.arrayValue?.first?["id"])
        let albums = try await h.operation("get", ["id": artist, "limit": .number(1)])
        #expect(albums["hasMore"] == .bool(true) && albums["next"] == .number(1))
        let row = try #require(albums["items"]?.arrayValue?.first)
        #expect(row["kind"] == .string("album"))
        let songs = try await h.operation("get", ["id": try #require(row["id"]), "offset": .number(1)])
        #expect(songs["hasMore"] == .bool(false) && songs["next"] == .number(2))
        let song = try #require(songs["items"]?.arrayValue?.first)
        let id = try #require(song["id"])
        let input = ["id": id, "selectedName": try #require(song["name"])]
        let denied = await h.invoke(h.fixture.call("open", input, approved: false))
        #expect(denied.failure != nil && h.service.opened == nil)
        let result = try await h.operation("open", input)
        #expect(result["opened"] == .bool(true))
        #expect(h.service.opened?.host == "music.apple.com")
        h.registry.suspend()
        await #expect(throws: AppleFailure.conflict) { try await h.operation("get", ["id": id]) }
        h.service.revokeAfterRead = true
        await #expect(throws: AppleFailure.revoked) { try await h.first("song") }
        #expect(h.service.writes == 0)
    }

    @Test func privateCreationThenAppendReadBackAndRejectReplay() async throws {
        let h = MusicHarness()
        try await h.bind()
        let created = try await h.operation("createplaylist", ["name": .string("合成示例")])
        #expect(created["verified"] == .bool(true))
        #expect(created["item"]?["isPublic"] == .bool(false))
        #expect(h.service.tracks.isEmpty)
        let input = try await h.appendFields()
        let call = h.fixture.call("append", input)
        let result = await h.invoke(call)
        #expect(result.value?["verified"] == .bool(true))
        #expect(result.value?["item"]?["id"] == input["id"])
        #expect(h.service.tracks == ["test.song"])
        #expect(await h.invoke(call).failure == .conflict)
        await #expect(throws: AppleFailure.conflict) { try await h.operation("append", input) }
        #expect(h.service.writes == 2)
    }

    @Test func changedVisibilityOrderTitleOrReadOnlyRejectBeforeSending() async throws {
        let h = MusicHarness()
        try await h.bind()
        let input = try await h.appendFields()
        h.service.isPublic = true
        await #expect(throws: AppleFailure.conflict) { try await h.operation("append", input) }
        h.service.isPublic = false
        h.service.tracks.reverse()
        await #expect(throws: AppleFailure.conflict) { try await h.operation("append", input) }
        h.service.tracks.reverse()
        h.service.title = "Other"
        await #expect(throws: AppleFailure.conflict) { try await h.operation("append", input) }
        h.service.title = "Example"
        h.service.editable = false
        await #expect(throws: AppleFailure.unauthorized) { try await h.operation("append", input) }
        #expect(h.service.writes == 0)
    }

    @Test func concurrentChangeWhileResolvingSongBlocksAppend() async throws {
        let h = MusicHarness()
        try await h.bind()
        let input = try await h.appendFields()
        h.service.changePlaylistWhenResolvingSong = true
        await #expect(throws: AppleFailure.conflict) { try await h.operation("append", input) }
        #expect(h.service.writes == 0)
        #expect(h.service.tracks == ["i.one", "i.two", "i.other"])
    }

    @Test func noReadOrWriteAfterLibraryOrAccountChange() async throws {
        let h = MusicHarness()
        try await h.bind()
        let input = try await h.appendFields()
        let requests = h.service.requests
        h.service.cloud = false
        await #expect(throws: AppleFailure.unavailable) { try await h.operation("append", input) }
        h.service.cloud = true
        h.service.user = "changed"
        await #expect(throws: AppleFailure.revoked) { try await h.operation("append", input) }
        #expect(h.service.requests == requests && h.service.writes == 0)
    }

    @Test func staleLeaseAndLateRevocationNeverVerifyWrites() async throws {
        let h = MusicHarness()
        try await h.bind()
        let call = h.fixture.call("createplaylist", ["name": .string("Example")])
        let before = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(60),
                                         validate: { throw AppleFailure.locked })
        await #expect(throws: AppleFailure.locked) { try await h.adapter.execute(before) }
        let expired = AppleServiceRequest(invocation: call, expires: .distantPast, validate: {})
        await #expect(throws: AppleFailure.timeout) { try await h.adapter.execute(expired) }
        #expect(h.service.requests == 0)
        h.service.revokeAfterWrite = true
        #expect(await h.invoke(call).failure == .unknown)
        #expect(h.service.writes == 1 && h.service.requests == 1)
        h.service.access = .authorized
        #expect(await h.invoke(call).failure == .conflict)
        #expect(h.service.writes == 1)
    }

    @Test func appendRequiresExactSongAndDisplayedVisibility() async throws {
        let h = MusicHarness()
        h.service.isPublic = true
        try await h.bind()
        let input = try await h.appendFields()
        for key in ["songName", "artist", "isPublic", "revision"] {
            var changed = input
            changed[key] = key == "isPublic" ? .bool(false) : .string("other")
            await #expect(throws: AppleFailure.conflict) { try await h.operation("append", changed) }
        }
        #expect(h.service.writes == 0)
        let result = try await h.operation("append", input)
        #expect(result["verified"] == .bool(true))
        #expect(result["item"]?["isPublic"] == .bool(true))
    }

    @Test func changedSongMetadataAfterAppendCannotVerifyTheApprovedSelection() async throws {
        let h = MusicHarness()
        try await h.bind()
        let call = try await h.fixture.call("append", h.appendFields())
        h.service.changeArtistAfterAppend = true
        #expect(await h.invoke(call).failure == .unknown)
        #expect(await h.invoke(call).failure == .conflict)
        #expect(h.service.writes == 1)
    }

    @Test func uncertainMutationsHaveNoRetry() async throws {
        let h = MusicHarness()
        try await h.bind()
        let input = try await h.appendFields()
        h.service.delayed = true
        await #expect(throws: AppleFailure.unknown) { try await h.operation("append", input) }
        #expect(h.service.writes == 1)
        h.service.drop = true
        await #expect(throws: AppleFailure.unknown) {
            try await h.operation("createplaylist", ["name": .string("Unverified")])
        }
        #expect(h.service.writes == 2)
    }

    @Test func limitedReadAndLargePlaylistsPageWithoutRevision() async throws {
        let h = MusicHarness()
        try await h.bind(["list", "get"])
        h.service.tracks = (1...251).map { "i.\($0)" }
        let playlist = try await h.first("playlist")
        let details = try await h.operation("get", ["id": try #require(playlist["id"]), "limit": .number(3)])
        #expect(details["revision"] == .string("") && h.service.childLimits == [3])
        try await h.bind()
        let input = try await h.appendFields()
        #expect(input["revision"] == .string(""))
        h.service.tracks.removeLast()
        let approved = try await h.appendFields()
        let result = try await h.operation("append", approved)
        #expect(result["verified"] == .bool(true))
        #expect(h.service.tracks.count == 251)
    }
}
