import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupX04MusicEntryTests {
    @Test func linksAndForeignRowsCannotInvokeMusic() async throws {
        let fixture = try ComponentMusicSessionTests.Fixture()
        let session = try await fixture.open()
        defer { session.close() }
        #expect(session.permits(.get) && session.permits(.open))
        #expect(fixture.requests.isEmpty)
        for path in ["music/lastfm", "install/music/lastfm", "install/music?source=lastfm",
                     "install/music#lastfm", "install/music%2Flastfm", "lastfm/getrecenttracks"] {
            let url = try #require(URL(string: "aides://" + path))
            #expect(OfficialInstallRequest.link(url) == nil)
        }
        let bare = try #require(URL(string: "aides://install/music"))
        #expect(OfficialInstallRequest.link(bare) == OfficialInstallRequest(id: "music"))
        for name in ["lastfm", "getrecenttracks", "scrobble"] {
            #expect(ComponentMusicAction(rawValue: name) == nil)
        }

        // Even an otherwise well-formed Apple row must be on the current page.
        // Neither a foreign reference nor one from a closed session qualifies.
        let foreign = try ComponentMusicItem(fixture.song.updating("id", .string("lastfm:old")))
        session.details(foreign)
        session.locate(foreign)
        session.choose(foreign)
        try await fixture.idle(session)
        #expect(session.song == nil && fixture.requests.isEmpty)

        try await fixture.selectSong(session)
        let stale = try #require(session.song)
        #expect(fixture.requests.count == 2)
        session.close()
        let next = try await fixture.open()
        defer { next.close() }
        next.details(stale)
        next.locate(stale)
        next.choose(stale)
        try await fixture.idle(next)
        #expect(next.song == nil && next.result == nil && fixture.requests.count == 2)
    }
}
