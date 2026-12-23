import AidesCore
import Foundation

extension ComponentClient {
    func musicSource(for page: ComponentJSON) -> ComponentJSON? {
        guard page.text("kind") == "view", let id = page["connector"],
              let source = bindings.first(where: { $0["id"] == id }),
              source["apple"]?.text("profile") == "apple.music" else { return nil }
        return source
    }
}

/// A music view never interprets the package's initial state as a selection.
enum ComponentMusicAction: String, CaseIterable {
    case list, search, get, open, createplaylist, append

    var mutation: Bool { self == .open || self == .createplaylist || self == .append }
    var template: ComponentJSON {
        let keys: [String]
        switch self {
        case .list: keys = ["kind", "offset"]
        case .search: keys = ["kind", "query", "offset"]
        case .get: keys = ["id", "offset"]
        case .open: keys = ["id", "selectedName"]
        case .createplaylist: keys = ["name"]
        case .append: keys = ["id", "selectedName", "revision", "isPublic", "songID", "songName", "artist"]
        }
        return .object(Dictionary(uniqueKeysWithValues: keys.map { ($0, .string("$state." + $0)) }))
    }

    @MainActor
    func enabled(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) -> Bool {
        guard let source = client.musicSource(for: binding), let grant = source["apple"],
              let version = source["version"]?.intValue, grant["revision"]?.intValue == version,
              UUID(uuidString: grant.text("device")) != nil, !grant.text("label").trimmed.isEmpty,
              source.strings("resources").contains("apple"), grant.strings("actions").contains(rawValue),
              let action = page.action(rawValue), action.text("operation") == rawValue, action["input"] == template,
              let op = client.nativeHostOperation(action, page: binding),
              let route = AppleRoute.resolve(op, caller: "view"), route.profile == "apple.music",
              route.requiresApproval == mutation, route.effects.contains("outbound"),
              let schema = op["input"]?["properties"]?.objectValue,
              let expected = template.objectValue else { return false }
        return expected.keys.allSatisfy { schema[$0] != nil }
    }
}

struct ComponentMusicItem: Identifiable, Equatable {
    let id: String
    let kind: LibraryMusicKind
    let name: String
    let artist: String
    let album: String
    let editable: Bool
    let isPublic: Bool

    static func valid(_ value: String, max: Int, optional: Bool = false) -> Bool {
        (optional || !value.trimmed.isEmpty) && value.utf8.count <= max &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    init(_ row: ComponentJSON) throws {
        guard row.objectValue?.count == 7, Self.valid(row.fieldID, max: 64),
              let kind = LibraryMusicKind(rawValue: row.text("kind")), Self.valid(row.text("name"), max: 512),
              let artist = row["artist"]?.stringValue, Self.valid(artist, max: 512, optional: true),
              let album = row["album"]?.stringValue, Self.valid(album, max: 512, optional: true),
              let editable = row["editable"]?.boolValue, let isPublic = row["isPublic"]?.boolValue,
              kind == .playlist || (!editable && !isPublic) else { throw ServerError.invalidResponse }
        id = row.fieldID
        self.kind = kind
        name = row.text("name")
        self.artist = artist
        self.album = album
        self.editable = editable
        self.isPublic = isPublic
    }

    var identity: ComponentJSON { .object(["id": .string(id), "selectedName": .string(name)]) }

    func verified(for action: ComponentMusicAction, input: ComponentJSON) -> Bool {
        guard editable, kind == .playlist else { return false }
        switch action {
        case .createplaylist: return !isPublic && name == input.text("name")
        case .append:
            return id == input.text("id") && name == input.text("selectedName") && input["isPublic"] == .bool(isPublic)
        default: return false
        }
    }
}

/// Only a get response can supply a writable destination. Large playlists
/// without a complete membership revision stay browsable but read-only.
struct ComponentMusicPage {
    typealias Item = ComponentMusicItem
    let action: ComponentMusicAction
    let item: Item?
    let revision: String
    let rows: [Item]
    let offsets: [Int]
    let next: Int?
    var offset: Int { offsets.last ?? 0 }
    var writable: Bool { item?.editable == true && !revision.isEmpty }

    init(_ data: ComponentJSON, action: ComponentMusicAction, kind: LibraryMusicKind,
         selection: Item?, offsets: [Int]) throws {
        self.action = action
        self.offsets = offsets
        let start = offsets.last ?? 0
        guard let raw = data["items"]?.arrayValue, raw.count <= 20,
              let more = data["hasMore"]?.boolValue, let n = data["next"]?.intValue,
              n == start + raw.count, !more || (!raw.isEmpty && n <= 10_000) else { throw ServerError.invalidResponse }
        rows = try raw.map(Item.init)
        guard Set(rows.map(\.id)).count == rows.count else { throw ServerError.invalidResponse }
        next = more ? n : nil
        if action == .get {
            guard let selection, data.objectValue?.count == 5, let row = data["item"],
                  let stamp = data["revision"]?.stringValue, Item.valid(stamp, max: 64, optional: true)
            else { throw ServerError.invalidResponse }
            let detail = try Item(row)
            guard detail.id == selection.id, detail.kind == selection.kind, stamp.isEmpty || detail.editable,
                  !rows.contains(where: { $0.id == detail.id }) else { throw ServerError.invalidResponse }
            let allowed: Set<LibraryMusicKind>
            switch detail.kind {
            case .artist: allowed = [.album]
            case .album, .playlist: allowed = [.song, .video]
            case .song, .video: allowed = []
            }
            guard rows.allSatisfy({ allowed.contains($0.kind) }) else { throw ServerError.invalidResponse }
            item = detail
            revision = stamp
        } else {
            guard action == .list || action == .search, kind != .video, data.objectValue?.count == 3,
                  rows.allSatisfy({ $0.kind == kind }) else { throw ServerError.invalidResponse }
            item = nil
            revision = ""
        }
    }
}
