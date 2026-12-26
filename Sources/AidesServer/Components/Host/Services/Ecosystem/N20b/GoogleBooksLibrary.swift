import AidesCore
import Foundation

extension GoogleBooksClient {
    private static let metadata = "id,title,access,updated,volumeCount,volumesLastUpdated"

    private static func shelf(_ raw: CJ) throws -> CJ {
        guard let id = raw["id"]?.intValue, (0...9_999_999_999).contains(id),
              let title = raw["title"]?.stringValue, !title.isEmpty, title.utf8.count <= 512,
              let access = raw["access"]?.stringValue, ["PUBLIC","PRIVATE"].contains(access),
              let count = raw["volumeCount"]?.intValue, count >= 0
        else { throw ComponentAdapterError.invalid }
        var fields: [String:CJ] = ["id":.string(String(id)), "shelf":.string(title), "visibility":.string(access),
                                  "count":.int(count), "mode":.string(writable(id) ? "review" : "readOnly")]
        for key in ["updated","volumesLastUpdated"] {
            if let value = raw[key] {
                guard let time = value.stringValue, !time.isEmpty, time.utf8.count <= 64 else { throw ComponentAdapterError.invalid }
                fields[key] = value
            }
        }
        return .object(fields)
    }

    // No provider writable flag. Restrict changes to ordinary reading lists
    // and custom shelves. Other system collections are browse-only.
    private static func writable(_ id: Int) -> Bool { [0,2,3,4].contains(id) || id > 1000 }

    func list() async throws -> CJ {
        let response = try await get(Self.shelves, ["fields":"items(" + Self.metadata + ")"])
        guard let rows = response["items"]?.arrayValue else { throw ComponentAdapterError.invalid }
        guard rows.count <= 100 else { throw ComponentAdapterError.limit }
        let items = try rows.map(Self.shelf)
        guard Set(items.compactMap { $0["id"]?.text }).count == items.count else { throw ComponentAdapterError.invalid }
        return .object(["items":.array(items)])
    }

    /// Read only IDs for the membership proof. A short or changing result
    /// cannot prove absence. No POST unless the selected shelf stayed stable.
    private func snapshot(_ id: String, volume: String) async throws -> (CJ, Bool, String) {
        let path = Self.shelves + [id]
        func selected() async throws -> CJ {
            let value = try Self.shelf(await get(path, ["fields":Self.metadata]))
            guard value["id"] == .string(id), value["mode"] == .string("review") else {
                throw ComponentAdapterError.denied
            }
            return value
        }
        let before = try await selected()
        guard let count = before["count"]?.intValue, count <= 800 else { throw ComponentAdapterError.limit }
        var ids = Set<String>()
        for _ in 0..<20 {
            let page = try await get(path + ["volumes"], ["fields":"totalItems,items(id)", "showPreorders":"true",
                                                        "maxResults":"40","startIndex":String(ids.count)])
            guard page["totalItems"] == .int(count),
                  let rows = page["items"]?.arrayValue ?? (count == 0 && page["items"] == nil ? [] : nil),
                  !rows.isEmpty || count == 0, rows.count <= 40 else { throw ComponentAdapterError.conflict }
            for row in rows {
                guard let value = row["id"]?.stringValue, Self.validVolume(value), ids.insert(value).inserted
                else { throw ComponentAdapterError.conflict }
            }
            if ids.count >= count { break }
        }
        guard ids.count == count, try await selected() == before else { throw ComponentAdapterError.conflict }
        let basis = CJ.array([.id(generation),before,.string(volume),.array(ids.sorted().map(CJ.string))])
        return (before, ids.contains(volume), ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(basis)))
    }

    func change(_ operation: String, _ input: CJ, shelf: String) async throws -> CJ {
        guard let id = Int(shelf), Self.writable(id) else { throw ComponentAdapterError.denied }
        guard let volume = input["volume"]?.stringValue, Self.validVolume(volume) else { throw ComponentAdapterError.invalid }
        let (before, present, revision) = try await snapshot(shelf, volume: volume)
        func output(_ row: CJ, _ included: Bool, _ version: String?) -> CJ {
            let info: [String:CJ] = ["id":.string(shelf), "shelf":row["shelf"] ?? .null, "visibility":row["visibility"] ?? .null,
                                     "volume":.string(volume), "membership":.string(included ? "present" : "absent")]
            var result: [String:CJ] = ["items":.array([.object(info)])]
            if let version {
                result.merge(info) { current,_ in current }
                result["revision"] = .string(version)
            }
            return .object(result)
        }
        if operation == "review" { return output(before, present, revision) }
        let adding = operation == "add"
        guard adding || operation == "remove", adding != present,
              input["shelf"] == before["shelf"], input["visibility"] == before["visibility"],
              input["revision"] == .string(revision), !adding || (before["count"]?.intValue ?? 800) < 800
        else { throw ComponentAdapterError.conflict }
        try Task.checkCancellation()
        let path = Self.shelves + [shelf, adding ? "addVolume" : "removeVolume"]
        let response = try await send(.googleBooksVolume, path, ["volumeId":volume])
        try Self.check(response)
        guard [200,204].contains(response.status), response.body.isEmpty else { throw ComponentAdapterError.unknown }
        do {
            let (after, now, _) = try await snapshot(shelf, volume: volume)
            guard now == adding, after["visibility"] == before["visibility"], after["shelf"] == before["shelf"]
            else { throw ComponentAdapterError.unknown }
            return output(after, now, nil)
        } catch { throw ComponentAdapterError.unknown }
    }
}
