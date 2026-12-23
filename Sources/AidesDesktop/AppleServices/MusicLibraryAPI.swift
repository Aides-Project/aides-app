import AidesCore
import Foundation

/// The only network operations are on the authorized personal library. Never
/// follow href/next, load artwork, resolve previews or accept user URLs.
enum MusicEndpoint: Sendable {
    case browse(LibraryMusicKind, String?, MusicWindow)
    case item(LibraryMusicKey)
    case children(LibraryMusicKey, MusicWindow)
    case catalog(LibraryMusicKey)
    case create(String)
    case append(LibraryMusicKey, LibraryMusicKey)

    var expectedStatus: Int {
        switch self {
        case .create: 201
        case .append: 204
        default: 200
        }
    }

    func request() throws -> URLRequest {
        var path: String
        var query: [URLQueryItem] = []
        var body: ComponentJSON?
        func page(_ window: MusicWindow) {
            query.append(.init(name: "limit", value: String(window.limit)))
            query.append(.init(name: "offset", value: String(window.offset)))
        }
        switch self {
        case let .browse(kind, term, window):
            path = kind.collection
            if let term {
                path = "search"
                query = [.init(name: "term", value: term), .init(name: "types", value: kind.type)]
            }
            page(window)
        case .item(let key): path = key.path
        case let .children(key, window):
            guard let relationship = key.kind.children else { throw AppleFailure.invalid }
            path = key.path + "/" + relationship
            page(window)
        case .catalog(let key):
            guard key.kind != .video else { throw AppleFailure.unavailable }
            path = key.path + "/catalog"
        case .create(let name):
            path = "playlists"
            body = .object(["attributes": .object(["name": .string(name), "isPublic": .bool(false)])])
        case let .append(playlist, song):
            guard playlist.kind == .playlist, song.kind == .song else { throw AppleFailure.invalid }
            path = playlist.path + "/tracks"
            body = .object(["data": .array([.object(["id": .string(song.id), "type": .string(song.kind.type)])])])
        }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.music.apple.com"
        parts.path = "/v1/me/library/" + path
        if !query.isEmpty {
            parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
                .replacingOccurrences(of: "%20", with: "+")
        }
        guard let url = parts.url else { throw AppleFailure.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func validate(status: Int) throws {
        guard status != expectedStatus else { return }
        switch status {
        case 401, 403: throw AppleFailure.unauthorized
        case 404, 409: throw AppleFailure.conflict
        case 400, 422: throw AppleFailure.invalid
        case 429: throw AppleFailure.busy
        default: throw expectedStatus == 200 ? AppleFailure.unavailable : AppleFailure.unknown
        }
    }

    func metadata(_ data: Data) throws -> MusicMetadataPage {
        let page: Response
        let allowed: [LibraryMusicKind]
        var limit = 1
        let decoder = JSONDecoder()
        switch self {
        case let .browse(kind, term, window):
            allowed = [kind]
            limit = window.limit
            if term != nil {
                page = try decoder.decode(Search.self, from: data).results[kind.type] ?? .init(data: [], next: nil)
            } else {
                page = try decoder.decode(Response.self, from: data)
            }
        case let .children(key, window):
            allowed = key.kind == .artist ? [.album] : [.song, .video]
            limit = window.limit
            page = try decoder.decode(Response.self, from: data)
        case .item(let key):
            allowed = [key.kind]
            page = try decoder.decode(Response.self, from: data)
            guard page.data.count == 1, page.data.first?.id == key.id else { throw AppleFailure.conflict }
        case .create:
            allowed = [.playlist]
            page = try decoder.decode(Response.self, from: data)
            guard page.data.count == 1 else { throw AppleFailure.unknown }
        case .append, .catalog: throw AppleFailure.invalid
        }
        guard page.data.count <= limit, page.next == nil || !page.data.isEmpty else { throw AppleFailure.invalid }
        return MusicMetadataPage(items: try page.data.map { try $0.metadata(allowed) }, more: page.next != nil)
    }

    func detailURL(_ data: Data) throws -> URL {
        guard case .catalog(let key) = self, key.kind != .video else { throw AppleFailure.invalid }
        let result = try JSONDecoder().decode(Response.self, from: data)
        guard result.data.count == 1, let entry = result.data.first, entry.type == key.kind.collection,
              let link = entry.attributes.url, link.utf8.count <= 2048,
              let parts = URLComponents(string: link), parts.scheme == "https", parts.host == "music.apple.com",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              !parts.percentEncodedPath.lowercased().contains("%2f"), !parts.path.contains("\\")
        else { throw AppleFailure.unavailable }

        // Explicit detail pages only, with no autoplay, station or playback
        // parameters. A song must be selected within its parent album.
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: false)
        let song = key.kind == .song
        guard path.count == 5, path[0].isEmpty, path[1].wholeMatch(of: /[a-z]{2}/) != nil,
              path[2] == (song ? "album" : key.kind.rawValue), !["", ".", ".."].contains(String(path[3])),
              path[3].rangeOfCharacter(from: .controlCharacters) == nil,
              path[4].wholeMatch(of: /([0-9]+|pl\.[A-Za-z0-9_-]+)/) != nil,
              let url = parts.url else { throw AppleFailure.unavailable }
        if song {
            guard entry.id.wholeMatch(of: /[0-9]+/) != nil, parts.percentEncodedQuery == "i=" + entry.id
            else { throw AppleFailure.unavailable }
        } else {
            guard parts.query == nil, path[4] == entry.id else { throw AppleFailure.unavailable }
        }
        return url
    }

    private struct Search: Decodable { let results: [String: Response] }
    private struct Response: Decodable {
        let data: [Resource]
        let next: String?
    }
    private struct Resource: Decodable {
        struct Attributes: Decodable {
            let name: String
            let artistName: String?
            let albumName: String?
            let canEdit: Bool?
            let isPublic: Bool?
            let url: String?
        }
        let type: String
        let id: String
        let attributes: Attributes

        func metadata(_ allowed: [LibraryMusicKind]) throws -> MusicMetadata {
            let name = attributes.name, artist = attributes.artistName ?? "", album = attributes.albumName ?? ""
            guard let kind = allowed.first(where: { $0.type == type }),
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  [name, artist, album].allSatisfy({
                      $0.utf8.count <= 512 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                  }) else { throw AppleFailure.invalid }
            return try MusicMetadata(key: .init(kind, id), name: name, artist: artist, album: album,
                                     editable: kind == .playlist && attributes.canEdit == true && attributes.isPublic != nil,
                                     isPublic: kind == .playlist && attributes.isPublic == true)
        }
    }
}

struct MusicMetadata: Equatable, Sendable {
    let key: LibraryMusicKey
    let name: String
    let artist: String
    let album: String
    let editable: Bool
    let isPublic: Bool

    func row(_ handle: String) -> ComponentJSON {
        .object(["id": .string(handle), "kind": .string(key.kind.rawValue), "name": .string(name),
                 "artist": .string(artist), "album": .string(album), "editable": .bool(editable),
                 "isPublic": .bool(isPublic)])
    }
}

struct MusicMetadataPage: Sendable {
    let items: [MusicMetadata]
    let more: Bool
}
