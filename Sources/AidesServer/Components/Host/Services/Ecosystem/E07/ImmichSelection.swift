import AidesCore
import CryptoKit
import Foundation

extension ImmichAPI {
    // Never expose Immich asset IDs, checksums, EXIF, names or paths. The
    // device-specific selection expires without any disk or thumbnail cache.
    private static let key = SymmetricKey(size:.bits256)
    struct Selection: Codable, Sendable {
        let asset: Asset
        let source: Album
        let destination: Album?
        let expires: Date
    }

    func row(_ asset: Asset, source: Album, destination: Album?, now: Date = .now) throws -> CJ {
        let id = UUID().uuidString.lowercased()
        let selection = Selection(asset:asset,source:source,destination:destination,expires:now.addingTimeInterval(300))
        let proof = try AES.GCM.seal(JSONEncoder().encode(selection),using:Self.key,
            authenticating:Data((authority + resource + id).utf8))
        guard let version = proof.combined?.base64EncodedString(), version.count <= 3072 else {
            throw ComponentAdapterError.limit
        }
        let writable = source.writable && asset.owner == user
        return .object(["id":.string(id),"version":.string(version),"date":.string(asset.created),
                        "online":.bool(asset.online),"editable":.bool(writable),
                        "addable":.bool(writable && destination?.writable == true)])
    }

    func resolve(_ input: CJ, now: Date = .now) throws -> Selection {
        let id = try Self.uuid(input.field("id"))
        guard input["resource"] == .string(resource), let token = input["version"]?.stringValue,
              token.utf8.count <= 3072, let data = Data(base64Encoded:token),
              let box = try? AES.GCM.SealedBox(combined:data),
              let plain = try? AES.GCM.open(box,using:Self.key,authenticating:Data((authority + resource + id).utf8)),
              let selection = try? JSONDecoder().decode(Selection.self,from:plain),
              selection.source.id == albumID, selection.expires > now else { throw ComponentAdapterError.conflict }
        return selection
    }

    func browse(_ input: CJ, major: Int, agent: Bool) async throws -> CJ {
        let source = try await album(albumID,major:major)
        // Shared materials are restricted to a person's native view.
        guard !agent || source.writable else { throw ComponentAdapterError.denied }
        let (items,next) = try await search(albumID,filters:input)
        if agent {
            guard items.allSatisfy({ $0.owner == user }) else { throw ComponentAdapterError.denied }
            return .object(["next":.int(next),"items":.array(items.map {
                .object(["day":.string(String($0.created.prefix(10)))])
            })])
        }
        var target: Album?
        if source.writable, let destinationID {
            do { target = try await album(destinationID,major:major) }
            catch ComponentAdapterError.conflict { target = nil }
        }
        let destination = target
        let rows = try items.map { try row($0,source:source,destination:destination) }
        return .object(["album":.string(source.name),"destination":.string(destination?.name ?? ""),
                        "editable":.bool(source.writable),"resource":.string(resource),
                        "items":.array(rows),"next":.int(next)])
    }

    func check(_ selection: Selection, major: Int) async throws {
        guard selection.expires > .now,
              try await album(albumID,major:major) == selection.source,
              try await search(albumID,id:selection.asset.id).0 == [selection.asset] else {
            throw ComponentAdapterError.conflict
        }
    }

    func membership(_ input: CJ, major: Int, adding: Bool) async throws -> CJ {
        let item = try resolve(input)
        guard item.source.writable, item.asset.owner == user else { throw ComponentAdapterError.denied }
        let target: Album
        let id = item.asset.id
        if adding {
            guard let destination = item.destination, destination.id == destinationID, destination.writable,
                  try await search(destination.id,id:id).0.isEmpty,
                  try await album(destination.id,major:major) == destination else {
                throw ComponentAdapterError.conflict
            }
            target = destination
        } else { target = item.source }
        try await check(item,major:major)
        let command: ServiceCommand = adding ? .replace(.object(["ids":.array([.string(id)])])) : .immichRemove(id:id)
        let result = try await json(["albums",target.id,"assets"],command:command)
        guard let rows = result.arrayValue, rows.count == 1,
              rows[0]["id"] == .string(id), rows[0]["success"] == .bool(true), rows[0]["error"] == nil else {
            throw ComponentAdapterError.unknown
        }
        let confirmed = try await album(target.id,major:major)
        guard confirmed.writable, confirmed.name == target.name,
              try await search(target.id,id:id).0 == (adding ? [item.asset] : []) else {
            throw ComponentAdapterError.unknown
        }
        return .object(["album":.string(confirmed.name),"verified":.bool(true)])
    }

    static func newName(_ input: CJ) throws -> String {
        guard let name = input["name"]?.stringValue, validName(name), name.utf8.count <= 96,
              name == name.trimmingCharacters(in:.whitespacesAndNewlines)
        else { throw ComponentAdapterError.invalid }
        return name
    }

    func create(_ input: CJ, major: Int) async throws -> CJ {
        let name = try Self.newName(input)
        _ = try await album(albumID,major:major)
        let result = try await json(["albums"],command:.post(.object(["albumName":.string(name)])))
        let id = try Self.uuid(result.field("id"))
        guard id != albumID, id != destinationID else { throw ComponentAdapterError.unknown }
        let saved = try await album(id,major:major)
        guard saved.writable, saved.name == name else { throw ComponentAdapterError.unknown }
        return .object(["album":.string(name),"albumID":.string(id),"verified":.bool(true)])
    }

    /// The provider deduplicates uploads. A duplicate is not a new copy or
    /// authority to read an arbitrary pre-existing library asset.
    func submit(_ jpeg: Data, major: Int) async throws -> CJ {
        _ = try await album(albumID,major:major)
        let result = try await json(["assets"],command:.immichUpload(data:jpeg))
        let id = try Self.uuid(result.field("id"))
        if result["status"] == .string("duplicate") {
            return .object(["created":.bool(false),"duplicate":.bool(true)])
        }
        guard result["status"] == .string("created") else { throw ComponentAdapterError.unknown }
        let saved = try Asset(await json(["assets",id]))
        guard saved.id == id, saved.owner == user, saved.online, Self.matches(jpeg,checksum:saved.checksum)
        else { throw ComponentAdapterError.unknown }
        return .object(["created":.bool(true),"duplicate":.bool(false)])
    }

    // Interoperate with the provider's original checksum. Authority always
    // comes from HTTPS plus a freshly validated user, album and selection.
    static func matches(_ data: Data, checksum: String) -> Bool {
        guard let expected = Data(base64Encoded:checksum) else { return false }
        return expected.count == 20 ? Data(Insecure.SHA1.hash(data:data)) == expected :
            Data(SHA256.hash(data:data)) == expected
    }
}
