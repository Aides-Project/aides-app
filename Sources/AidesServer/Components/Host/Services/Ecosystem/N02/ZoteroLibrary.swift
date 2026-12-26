import AidesCore
import Foundation

/// A selector is the exact library authorized in this Area. Neither a result
/// link nor a title can choose or replace the library or the object key.
struct ZoteroLibrary: Sendable {
    let resource: String
    let path: [String]
    let id: Int
    var group: Bool { path[0] == "groups" }

    init(_ selector: String?, input: CJ, writing: Bool) throws {
        guard let selector, selector.wholeMatch(of: /(?:users|groups)\/[1-9][0-9]{0,12}/) != nil,
              input["resource"] == .string(selector) || (!writing && input["resource"] == nil),
              let number = Int(selector.split(separator: "/")[1]) else { throw ComponentAdapterError.denied }
        resource = selector
        path = selector.components(separatedBy: "/")
        id = number
    }

    static func key(_ value: String?) throws -> String {
        guard let value, value.wholeMatch(of: /[23456789ABCDEFGHIJKLMNPQRSTUVWXYZ]{8}/) != nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func doi(_ value: String) -> String? {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = lower.replacing(/^(?:https?:\/\/(?:dx\.)?doi\.org\/|doi:\s*)/, with: "")
        guard normalized.utf8.count <= 512, normalized.wholeMatch(of: /10\.[0-9]{4,9}\/[^\s<>]+/) != nil,
              normalized.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return normalized
    }

    func verify(_ current: CJ, subject: String, operation: String, writing: Bool) throws {
        let denied = ComponentAdapterError.denied
        guard let user = current["userID"]?.intValue, String(user) == subject, user > 0,
              let access = current["access"], group || user == id else { throw denied }
        let grant = group ? (access["groups"]?[String(id)] ?? access["groups"]?["all"]) : access["user"]
        guard grant?["library"] == .bool(true), !writing || grant?["write"] == .bool(true) else { throw denied }
        // Group keys have library/write grants. Personal keys have separate
        // notes/files flags. Aides always requires distinct per-operation grants.
        for (name, flag) in [("notes","notes"), ("attachments","files")] where operation == name {
            guard grant?[flag] == .bool(true) || (group && grant?[flag] == nil) else { throw denied }
        }
    }

    func verifyGroupWrite(_ response: CJ, subject: String) throws {
        guard group, response["id"] == .int(id), let data = response["data"], let uid = Int(subject),
              data["libraryEditing"] == .string("members") || data["libraryEditing"] == .string("admins"),
              data["owner"] == .int(uid) || data["admins"]?.list.contains(.int(uid)) == true ||
                (data["libraryEditing"] == .string("members") && data["members"]?.list.contains(.int(uid)) == true)
        else { throw ComponentAdapterError.denied }
    }

    /// A bibliography request never returns raw notes, files, tags from other
    /// libraries, attachment paths, HTML, or a URL chosen by the remote record.
    func validate(_ row: CJ, expected: String? = nil, kind: String? = nil) throws -> CJ {
        let key = try Self.key(row["key"]?.stringValue)
        guard row["library"]?["type"] == .string(group ? "group" : "user"),
              row["library"]?["id"] == .int(id), expected == nil || key == expected,
              let version = row["version"]?.intValue, (1...9_007_199_254_740_991).contains(version),
              let data = row["data"], data["version"] == .int(version), data["key"] == .string(key)
        else { throw ComponentAdapterError.denied }
        switch kind {
        case "collection":
            guard data["itemType"] == nil, data["name"]?.stringValue != nil else { throw ComponentAdapterError.invalid }
        case "note", "attachment":
            guard data["itemType"]?.stringValue == kind else { throw ComponentAdapterError.denied }
        default:
            guard let type = data["itemType"]?.stringValue, !type.isEmpty,
                  !["note", "attachment", "annotation"].contains(type), data["parentItem"] == nil,
                  data["title"]?.stringValue != nil else { throw ComponentAdapterError.denied }
        }
        return data
    }

    func source(_ key: String, collection: Bool = false) -> String {
        "https://www.zotero.org/" + resource + (collection ? "/collections/" : "/items/") + key
    }

    static func plain(_ raw: String) throws -> String {
        guard raw.utf8.count <= 262_144 else { throw ComponentAdapterError.limit }
        // No web view, attributed HTML importer or fetches of embedded URLs.
        var result = "", inside = false
        for char in raw {
            if char == "<" { inside = true; result.append(" ") }
            if !inside { result.append(char) }
            if char == ">" { inside = false }
        }
        for (entity, value) in [("&nbsp;"," "),("&quot;","\""),("&apos;","'"),("&#39;","'"),
                                ("&lt;","<"),("&gt;",">"),("&amp;","&")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        let text = result.split(whereSeparator: \.isWhitespace).joined(separator:" ")
        guard text.utf8.count <= 16_384 else { throw ComponentAdapterError.limit }
        return text
    }

    func metadata(_ data: CJ) throws -> CJ {
        guard let key = data["key"]?.stringValue, let version = data["version"]?.intValue,
              let title = data["title"]?.stringValue, let modified = data["dateModified"]?.stringValue,
              data["deleted"] == nil || data["deleted"] == .int(0) || data["deleted"] == .bool(false)
        else { throw ComponentAdapterError.invalid }
        let names = data["creators"]?.list.map {
            $0["name"]?.stringValue ?? [$0["firstName"]?.stringValue, $0["lastName"]?.stringValue]
                .compactMap { $0 }.joined(separator: " ")
        } ?? []
        let tags = data["tags"]?.list.compactMap { $0["tag"]?.stringValue } ?? []
        let fields: [String:String] = [
            "id":key, "version":String(version), "title":title, "creators":names.joined(separator:" · "),
            "doi":data["DOI"]?.text ?? "", "date":data["date"]?.text ?? "", "updated":modified,
            "added":data["dateAdded"]?.text ?? "", "journal":data["publicationTitle"]?.text ?? "",
            "kind":data["itemType"]?.text ?? "", "tags":tags.joined(separator:" · "),
            "collections":data["collections"]?.strings.joined(separator:", ") ?? "", "link":source(key),
            "resource":resource
        ]
        guard fields.values.allSatisfy({ $0.utf8.count <= 8192 }) else { throw ComponentAdapterError.limit }
        return .object(fields.mapValues(CJ.string))
    }
}
