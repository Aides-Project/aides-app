import AidesCore
import Foundation

/// A projection is bound to a signed catalog, never the reverse. Neither
/// the bundle nor a cached website response can introduce an entry.
struct CenterProjection: Sendable {
    let index: ComponentJSON
    let records: [String: ComponentJSON]
    let files: [String: [ImageReference]]

    @concurrent static func make(_ content: ComponentJSON, catalog: ComponentJSON, locale: String,
                                 artwork: CenterArtworkIndex?, scope: UUID, expiry: Date?) async -> Self? {
        guard content["schemaVersion"]?.intValue == 1, content.text("locale") == locale,
              let list = content["entries"]?.arrayValue else { return nil }
        let official = Dictionary(grouping: catalog.items("entries"), by: \.fieldID)
        let records = Dictionary(grouping: list, by: \.fieldID)
        let matched = list.filter { record in
            let id = record.fieldID
            guard let candidates = official[id], candidates.count == 1, records[id]?.count == 1,
                  let entry = candidates.first, entry.text("repository") == "Aides-Project/comp-" + id,
                  CenterMedia.matches(record, entry: entry) else { return false }
            return true
        }
        let ids = Set(matched.map(\.fieldID))
        let features = content.items("features").filter { ids.contains($0.fieldID) }
        let daily = content.items("daily").filter { ids.contains($0.stringValue ?? "") }
        let topics = content.items("topics").compactMap { topic -> ComponentJSON? in
            var seen = Set<String>()
            let members = topic.strings("members").filter { ids.contains($0) && seen.insert($0).inserted }
            guard !members.isEmpty else { return nil }
            let image = members.contains(topic.text("imageID")) ? topic.text("imageID") : ""
            return topic.updating("members", .array(members.map(ComponentJSON.string))).updating("imageID", .string(image))
        }
        let index = content.updating("entries", .array(matched)).updating("daily", .array(daily))
            .updating("features", .array(features)).updating("topics", .array(topics))
        var files = [String: [ImageReference]]()
        for record in matched {
            guard !Task.isCancelled else { return nil }
            let id = record.fieldID
            for kind in CenterArtwork.artwork.keys {
                guard let rows = record["assets"]?[kind]?.arrayValue, rows.count <= 2 else { continue }
                for row in rows {
                    guard row.objectValue?.count == 6, rows.filter({ $0["scale"] == row["scale"] }).count == 1,
                          let png = CenterAsset(row, kind: kind, component: id, session: scope) else { continue }
                    func append(_ format: ImageFormat, digest: String, bytes: Int) {
                        if let file = ImageReference(source: "aides.official", scope: scope, resource: id,
                                                     kind: kind, original: png.digest, digest: digest, format: format,
                                                     bytes: bytes, width: png.width, height: png.height, scale: png.scale,
                                                     policy: .publicCache, expiresAt: expiry) {
                            files[id, default: []].append(file)
                        }
                    }
                    if catalog["artworkVersion"]?.intValue == 1,
                       let file = artwork?.file(png: png.digest, kind: kind, scale: png.scale),
                       let bytes = file["bytes"]?.intValue {
                        append(.webp, digest: file.text("sha256"), bytes: bytes)
                    }
                    append(.png, digest: png.digest, bytes: png.bytes)
                }
            }
        }
        return Self(index: index, records: Dictionary(uniqueKeysWithValues: matched.map { ($0.fieldID, $0) }), files: files)
    }

    func candidates(_ id: String, kind: String, scale: Int) -> [ImageReference] {
        let choices = (files[id] ?? []).filter { $0.kind == kind }
        return choices.filter { $0.scale == scale } + choices.filter { $0.scale != scale }
    }

    func initialImages(scale: Int) -> [[ImageReference]] {
        var result = [[ImageReference]]()
        if let feature = index.items("features").first {
            result.append(candidates(feature.fieldID, kind: "banner", scale: scale))
            result.append(candidates(feature.fieldID, kind: "mono", scale: scale))
            result.append(candidates(feature.fieldID, kind: "color", scale: scale))
        }
        var seen = Set<String>()
        for id in (index.strings("daily") + index.items("entries").map(\.fieldID))
            .filter({ seen.insert($0).inserted }).prefix(12) {
            result.append(candidates(id, kind: "color", scale: scale))
        }
        for topic in index.items("topics").prefix(4) {
            result.append(candidates(topic.text("imageID"), kind: "illustration", scale: scale))
        }
        return result.filter { !$0.isEmpty }
    }
}
