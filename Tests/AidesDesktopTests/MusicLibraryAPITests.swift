import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MusicLibraryAPITests {
    @Test func scopedRequestsAndMinimalProjection() throws {
        let endpoint = MusicEndpoint.browse(.artist, "A + B&term=雪", .init(offset: 5, limit: 2))
        let request = try endpoint.request()
        #expect(request.url?.absoluteString == "https://api.music.apple.com/v1/me/library/search?term=A+%2B+B%26term%3D%E9%9B%AA&types=library-artists&limit=2&offset=5")
        #expect(!request.httpShouldHandleCookies)
        #expect(request.httpMethod == "GET")
        let reply = Data(#"{"results":{"library-artists":{"data":[{"id":"r.example","type":"library-artists","attributes":{"name":"Example","artwork":{"url":"not allowed"},"curatorName":"not allowed"}}],"next":"https://other.invalid"}}}"#.utf8)
        let page = try endpoint.metadata(reply)
        #expect(page.more)
        let row = try #require(page.items.first?.row("handle"))
        #expect(row["kind"] == .string("artist"))
        #expect(row["id"] == .string("handle"))
        #expect(row["name"] == .string("Example"))
        #expect(!String(describing: row).contains("not allowed"))
        #expect(!String(describing: row).contains("r.example"))
        #expect(try endpoint.metadata(Data(#"{"results":{}}"#.utf8)).items.isEmpty)
        let other = try MusicEndpoint.item(.init(.album, "l.test"))
        #expect(throws: AppleFailure.conflict) {
            try other.metadata(Data(#"{"data":[{"id":"l.other","type":"library-albums","attributes":{"name":"Other"}}]}"#.utf8))
        }
    }

    @Test func metadataDropsPlaybackFieldsAndRequiresKnownVisibilityForEditing() throws {
        let endpoint = MusicEndpoint.browse(.playlist, nil, .init(offset: 0, limit: 2))
        let raw = Data(#"""
        {"data":[
            {"type":"library-playlists","id":"p.hidden","attributes":{"name":"Synthetic","canEdit":true,
                "previews":[{"url":"https://example.invalid/preview"}],"playParams":{"id":"discard"}}},
            {"type":"library-playlists","id":"p.visible","attributes":{"name":"Example","isPublic":true}}
        ]}
        """#.utf8)
        let items = try endpoint.metadata(raw).items
        try #require(items.count == 2)
        #expect(items.allSatisfy { !$0.editable })
        #expect(items[1].isPublic)
        let row = try #require(items[0].row("opaque").objectValue)
        #expect(Set(row.keys) == Set(["id", "kind", "name", "artist", "album", "editable", "isPublic"]))
        #expect(row["id"] == .string("opaque"))
        let encoded = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        #expect(!encoded.contains("example.invalid") && !encoded.contains("discard") && !encoded.contains("p.hidden"))
    }

    @Test func writeOnlyTheSelectedReferenceAndRecognizeAmbiguousReplies() throws {
        let create = MusicEndpoint.create("雪")
        let request = try create.request()
        #expect(request.url?.absoluteString == "https://api.music.apple.com/v1/me/library/playlists")
        #expect(request.httpMethod == "POST")
        #expect(try JSONDecoder().decode(ComponentJSON.self, from: #require(request.httpBody)) ==
                .object(["attributes": .object(["name": .string("雪"), "isPublic": .bool(false)])]))
        try create.validate(status: 201)
        let append = try MusicEndpoint.append(.init(.playlist, "p.test"), .init(.song, "i.selected"))
        let write = try append.request()
        #expect(write.url?.absoluteString == "https://api.music.apple.com/v1/me/library/playlists/p.test/tracks")
        #expect(try JSONDecoder().decode(ComponentJSON.self, from: #require(write.httpBody)) ==
                .object(["data": .array([.object(["id": .string("i.selected"), "type": .string("library-songs")])])]))
        try append.validate(status: 204)
        for operation in [create, append] {
            #expect(throws: AppleFailure.unknown) { try operation.validate(status: 503) }
            #expect(throws: AppleFailure.unknown) { try operation.validate(status: 200) }
            #expect(throws: AppleFailure.busy) { try operation.validate(status: 429) }
            #expect(throws: AppleFailure.unauthorized) { try operation.validate(status: 403) }
        }
    }

    @Test func trustedDetailPageOnly() throws {
        func lookup(_ link: String) throws -> URL {
            let endpoint = try MusicEndpoint.catalog(.init(.song, "i.test"))
            let data = Data(#"{"data":[{"id":"20","type":"songs","attributes":{"url":"\#(link)","name":"Synthetic"}}]}"#.utf8)
            return try endpoint.detailURL(data)
        }
        let valid = "https://music.apple.com/us/album/example/10?i=20"
        #expect(try lookup(valid).absoluteString == valid)
        for link in [valid + "&play=1", valid + "1", valid + "#play", "file:///music",
                     "https://music.apple.com@example.org/us/album/example/10?i=20",
                     "https://music.apple.com/us/album/../10?i=20",
                     "https://music.apple.com/us/album/a%2Fa/10?i=20"] {
            #expect(throws: AppleFailure.unavailable) { try lookup(link) }
        }
    }
}
