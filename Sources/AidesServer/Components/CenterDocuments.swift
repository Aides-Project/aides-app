import AidesCore
import Foundation

/// Website content is descriptive only. Never merge one of these objects into a
/// registry entry, review, or installation request.
enum CenterDocuments {
    static let failure = StorageError("Component information is unavailable.")
    static let indexLimit = 2 * 1024 * 1024
    static let detailLimit = 512 * 1024
    static let base = "/component-center/v1/"
    static let artwork = CenterArtwork.artwork
    static let identity = ["ownerID", "repositoryID", "id", "version", "commit", "digest", "minAidesVersion"]

    static func decode(_ bytes: Data, locale: String) throws -> CJ {
        guard ["en","zh"].contains(locale), !bytes.starts(with: [0xef,0xbb,0xbf]),
              String(data: bytes, encoding: .utf8) != nil,
              // Constrain every numeric field before Double conversion. An
              // unknown Boolean extension must not suppress unrelated rows.
              let json = try? PackageJSON.decode(bytes, path: "center", maxDepth: 10, unsignedNumberKeys:
                ["schemaVersion","ownerID","repositoryID","bytes","width","height","scale"]),
              json["schemaVersion"] == .int(1), json["locale"] == .string(locale)
        else { throw failure }
        return json
    }

    private static func plain(_ value: CJ?, _ max: Int) -> Bool {
        guard let text = value?.stringValue, text.utf8.count <= max else { return false }
        return !text.unicodeScalars.contains {
            $0.properties.isBidiControl || ($0.properties.generalCategory == .control && !"\n\r\t".unicodeScalars.contains($0))
        } && !text.contains(/<\/?[a-zA-Z][^>]*>|\]\s*\(/)
    }

    private static func file(_ item: CJ, art: String? = nil) -> Bool {
        guard let hash = item["sha256"]?.stringValue, hash.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let bytes = item["bytes"]?.intValue, bytes > 0 else { return false }
        guard let art else {
            return item.objectValue?.count == 3 && bytes <= detailLimit &&
                item["path"] == .string(base + "details/" + hash + ".json")
        }
        guard let spec = artwork[art], let scale = item["scale"]?.intValue, (1...2).contains(scale) else { return false }
        return item.objectValue?.count == 6 && bytes <= spec.limit &&
            item["path"] == .string(base + "assets/" + hash + ".png") &&
            item["width"] == .int(spec.width * scale) && item["height"] == .int(spec.height * scale)
    }

    /// Omit mismatched identities and strip unknown fields. A broken image or
    /// detail pointer must not take down the description or other entries.
    static func index(_ source: CJ, signed: [CJ]) throws -> CJ {
        guard let entries = source["entries"]?.arrayValue, entries.count <= 1024,
              source["daily"]?.arrayValue != nil, source["features"]?.arrayValue != nil,
              source["topics"]?.arrayValue != nil else { throw failure }
        let official = Dictionary(uniqueKeysWithValues: signed.map { ($0["id"]!.text, $0) })
        let counts = Dictionary(grouping: entries, by: { $0["id"]?.text ?? "" })
        var ids = Set<String>()
        let rows: [CJ] = entries.compactMap { item in
            guard let id = item["id"]?.stringValue, counts[id]?.count == 1, let match = official[id],
                  identity.allSatisfy({ item[$0] == match[$0] }),
                  plain(item["name"],512), plain(item["englishName"],512), plain(item["summary"],2048),
                  let keywords = item["keywords"]?.arrayValue, keywords.count <= 16,
                  keywords.allSatisfy({ plain($0,512) }) else { return nil }
            var fields = [String:CJ]()
            for key in identity + ["name","englishName","summary","keywords"] { fields[key] = item[key] }
            if let detail = item["detail"], file(detail) { fields["detail"] = detail }
            var images = [String:CJ]()
            for key in artwork.keys {
                var seen = Set<Int>()
                let valid = (item["assets"]?[key]?.list ?? []).filter {
                    file($0, art:key) && seen.insert($0["scale"]!.intValue!).inserted
                }
                images[key] = .array(valid)
            }
            fields["assets"] = .object(images)
            ids.insert(id)
            return .object(fields)
        }
        func members(_ list: CJ?) -> [CJ] {
            var seen = Set<String>()
            return (list?.list ?? []).filter { ids.contains($0.text) && seen.insert($0.text).inserted }
        }
        var featured = Set<String>()
        let features = (source["features"]?.list ?? []).filter {
            guard let id = $0["id"]?.stringValue, ids.contains(id), $0.objectValue?.count == 3,
                  plain($0["title"],512), plain($0["subtitle"],2048) else { return false }
            return featured.insert(id).inserted
        }
        var topicIDs = Set<String>()
        let topics: [CJ] = (source["topics"]?.list ?? []).compactMap { row in
            let items = members(row["members"])
            guard !items.isEmpty, let id = row["id"]?.stringValue, PackageContract.validID(id),
                  plain(row["title"],512), let tint = row["tint"]?.stringValue, ["blue","purple","sand"].contains(tint),
                  topicIDs.insert(id).inserted else { return nil }
            let picture = row["imageID"]?.text ?? ""
            return .object(["id":.string(id), "title":row["title"]!, "tint":.string(tint),
                            "imageID":.string(ids.contains(picture) ? picture : ""), "members":.array(items)])
        }
        return .object(["schemaVersion":.int(1), "locale":source["locale"] ?? .null,
                        "entries":.array(rows), "daily":.array(members(source["daily"])),
                        "features":.array(features), "topics":.array(topics)])
    }

    private static func version(_ value: CJ?) -> String? {
        guard let text = value?.stringValue, text.utf8.count <= 64, let parts = try? PackageContract.version(text),
              parts.map(String.init).joined(separator: ".") == text else { return nil }
        return text
    }

    static func detail(_ source: CJ, entry: CJ) throws -> CJ {
        guard identity.allSatisfy({ source[$0] == entry[$0] }), let id = entry["id"]?.stringValue,
              plain(source["usage"],16384), plain(source["question"],2048), plain(source["result"],2048),
              let samples = source["samples"]?.arrayValue, samples.count <= 16,
              let history = source["history"]?.arrayValue, history.count <= 1024 else { throw failure }
        let cards = samples.filter {
            $0.objectValue?.count == 3 && plain($0["label"],512) && plain($0["value"],512) &&
                ["cloud.sun","sun.max","cloud.rain"].contains($0["symbol"]?.text ?? "")
        }
        var seen = Set<String>()
        let changes: [CJ] = history.compactMap { item in
            guard let version = version(item["version"]), plain(item["changes"],16384),
                  let language = item["language"]?.stringValue, ["en","zh"].contains(language),
                  let minimum = item["minAidesVersion"], minimum == .string("") || Self.version(minimum) != nil,
                  version != entry["version"]?.text || minimum == entry["minAidesVersion"],
                  seen.insert(version).inserted else { return nil }
            let url = "https://github.com/Aides-Project/comp-\(id)/releases/tag/v\(version)"
            return .object(["version":.string(version), "changes":item["changes"]!, "language":.string(language),
                            "minAidesVersion":minimum, "releaseURL":.string(item["releaseURL"] == .string(url) ? url : "")])
        }
        var fields: [String:CJ] = ["samples":.array(cards), "history":.array(changes.sorted {
            (try? PackageContract.precedes($1["version"]!.text, $0["version"]!.text)) == true
        })]
        for key in identity + ["schemaVersion","locale","usage","question","result"] { fields[key] = source[key] }
        return .object(fields)
    }
}

extension CenterArtworkIndex {
    /// Only a v1 index already filtered against the signed catalog may be used.
    /// Keep the manifest's canonical order even if the catalog order changes.
    func project(locale: String, digest: String, index: CJ) throws -> CJ {
        guard index["locale"] == .string(locale), content["center"]?[locale] == .string(digest),
              var fields = content.objectValue else { throw CenterDocuments.failure }
        var visible = Set<String>()
        for row in index["entries"]?.list ?? [] {
            for kind in ["illustration","banner"] {
                for original in row["assets"]?[kind]?.list ?? [] {
                    guard let png = original["sha256"]?.stringValue, let scale = original["scale"]?.intValue,
                          file(png:png,kind:kind,scale:scale) != nil else { continue }
                    visible.insert(png + kind + String(scale))
                }
            }
        }
        fields["entries"] = .array((content["entries"]?.list ?? []).filter { item in
            guard let png = item["png"]?.stringValue, let kind = item["kind"]?.stringValue,
                  let scale = item["scale"]?.intValue else { return false }
            return visible.contains(png + kind + String(scale))
        })
        return .object(fields)
    }
}
