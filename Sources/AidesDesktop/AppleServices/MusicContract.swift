import AidesCore
import CryptoKit
import Foundation

enum LibraryMusicKind: String, Sendable {
    case song, album, artist, playlist, video

    var collection: String { self == .video ? "music-videos" : rawValue + "s" }
    var type: String { "library-" + collection }
    var children: String? {
        switch self {
        case .album, .playlist: "tracks"
        case .artist: "albums"
        default: nil
        }
    }
}

struct MusicWindow: Sendable {
    let offset: Int
    let limit: Int
}

struct MusicAppend: Sendable {
    let playlist: String
    let name: String
    let revision: String
    let isPublic: Bool
    let song: String
    let title: String
    let artist: String
}

enum LibraryMusicOperation: Sendable {
    case browse(LibraryMusicKind, String?, MusicWindow)
    case get(String, MusicWindow)
    case open(String, String)
    case create(String)
    case append(MusicAppend)

    static let operations = ["list", "search", "get", "open", "createplaylist", "append"]

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.music", !call.authorization, call.caller == "view",
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval == call.mutation,
              !call.mutation || call.approver != nil else { throw AppleFailure.unauthorized }
        guard route.accepts(input: call.input), let input = call.input.objectValue else { throw AppleFailure.invalid }

        func only(_ keys: Set<String>) throws {
            guard keys.isSuperset(of: input.keys) else { throw AppleFailure.invalid }
        }
        func text(_ key: String, _ max: Int = 64) throws -> String {
            guard let value = input[key]?.stringValue, value.utf8.count <= max,
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  (key == "artist" && value.isEmpty) || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw AppleFailure.invalid }
            return value
        }
        func page() throws -> MusicWindow {
            guard let offset = (input["offset"] ?? .number(0)).intValue, (0...10_000).contains(offset),
                  let limit = (input["limit"] ?? .number(20)).intValue, (1...25).contains(limit)
            else { throw AppleFailure.invalid }
            return MusicWindow(offset: offset, limit: limit)
        }

        switch call.operation {
        case "list", "search":
            let search = call.operation == "search"
            try only(search ? ["kind", "query", "offset", "limit"] : ["kind", "offset", "limit"])
            guard let kind = try LibraryMusicKind(rawValue: text("kind")), kind != .video else { throw AppleFailure.invalid }
            self = try .browse(kind, search ? text("query", 128) : nil, page())
        case "get":
            try only(["id", "offset", "limit"])
            self = try .get(text("id"), page())
        case "open":
            try only(["id", "selectedName"])
            self = try .open(text("id"), text("selectedName", 512))
        case "createplaylist":
            try only(["name"])
            let name = try text("name", 128)
            guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { throw AppleFailure.invalid }
            self = .create(name)
        case "append":
            try only(["id", "selectedName", "revision", "isPublic", "songID", "songName", "artist"])
            guard let isPublic = input["isPublic"]?.boolValue else { throw AppleFailure.invalid }
            self = try .append(MusicAppend(playlist: text("id"), name: text("selectedName", 512),
                                           revision: text("revision"), isPublic: isPublic,
                                           song: text("songID"), title: text("songName", 512), artist: text("artist", 512)))
        default: throw AppleFailure.unsupported
        }
    }
}

struct LibraryMusicKey: Hashable, Sendable {
    let kind: LibraryMusicKind
    let id: String

    init(_ kind: LibraryMusicKind, _ id: String) throws {
        guard id.utf8.count <= 160, id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
        else { throw AppleFailure.invalid }
        self.kind = kind
        self.id = id
    }

    var path: String { kind.collection + "/" + id }
}

enum MusicScope {
    // A change to MusicKit's authorization invalidates the binding. Neither the
    // Music user token nor an account identifier leaves the target device.
    static func reference(_ call: AppleInvocation, actions: [String], authorization: String) -> String {
        let mask = LibraryMusicOperation.operations.map { actions.contains($0) ? "1" : "0" }.joined()
        let ids = [call.workspace, call.target, call.area, call.installation, call.binding, call.generation]
        let scope = ids.map(\.uuidString) + [call.profile, call.component, mask]
        let key = SymmetricKey(data: Data(authorization.utf8))
        let tag = HMAC<SHA256>.authenticationCode(for: Data(scope.joined(separator: "\0").utf8), using: key)
        return mask + "." + Data(tag).base64EncodedString()
    }

    static func actions(_ call: AppleInvocation) -> [String] {
        zip(LibraryMusicOperation.operations, call.resource).compactMap { $1 == "1" ? $0 : nil }
    }

    static func permits(_ call: AppleInvocation, authorization: String) -> Bool {
        let actions = actions(call)
        return actions.contains(call.operation) && reference(call, actions: actions, authorization: authorization) == call.resource
    }
}

/// IDs from Apple never enter component rows. Drop short-lived handles on
/// suspension and never resolve a selection from another client or project.
struct MusicHandles {
    private struct Entry {
        let key: LibraryMusicKey
        let source: String
        let origin: UUID
        let project: UUID?
        let expires: ContinuousClock.Instant
    }

    private var entries: [String: Entry] = [:]

    mutating func issue(_ key: LibraryMusicKey, for call: AppleInvocation) -> String {
        if entries.count >= 1024 {
            entries = entries.filter { $0.value.expires > .now }
            if entries.count >= 1024, let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
        let id = UUID().uuidString
        entries[id] = Entry(key: key, source: call.resource, origin: call.origin, project: call.project,
                            expires: .now.advanced(by: .seconds(600)))
        return id
    }

    func resolve(_ id: String, for call: AppleInvocation) throws -> LibraryMusicKey {
        guard let entry = entries[id], entry.expires > .now, entry.source == call.resource,
              entry.origin == call.origin, entry.project == call.project else { throw AppleFailure.conflict }
        return entry.key
    }
}
