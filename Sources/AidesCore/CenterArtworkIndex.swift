import Foundation

/// A mapping of existing PNGs to optional, static WebP files. Neither a
/// descriptor nor a PNG digest grants access to a component or a URL.
public struct CenterArtworkIndex: Sendable {
    public static let limit = 1024 * 1024
    public let content: ComponentJSON
    private struct Key: Hashable {
        let png: String
        let kind: String
        let scale: Int
    }
    private let files: [Key:ComponentJSON]

    public init(data: Data) throws {
        guard data.count <= Self.limit, !data.starts(with:[0xef,0xbb,0xbf]),
              String(data:data, encoding:.utf8) != nil else { throw Self.failure }
        try self.init(ComponentJSONDocument.decode(data, path:"artwork", maxDepth:4, unsignedIntegersOnly:true))
    }

    private static let failure = StorageError("Invalid component artwork index.")

    public init(_ content: ComponentJSON) throws {
        func hash(_ value: ComponentJSON?) -> String? {
            guard let text = value?.stringValue, text.utf8.count == 64,
                  text.wholeMatch(of: /[a-f0-9]{64}/) != nil else { return nil }
            return text
        }
        guard content.objectValue?.count == 3, content["schemaVersion"]?.intValue == 1,
              let center = content["center"]?.objectValue, center.count == 2,
              hash(center["en"]) != nil, hash(center["zh"]) != nil,
              let rows = content["entries"]?.arrayValue, rows.count <= 4096 else { throw Self.failure }

        var files = [Key:ComponentJSON]()
        var sizes = [String:(Int,Int,Int)]()
        var previous: (String,String,Int)?
        for row in rows {
            guard row.objectValue?.count == 9, let png = hash(row["png"]), let digest = hash(row["sha256"]),
                  let kind = row["kind"]?.stringValue, kind == "banner" || kind == "illustration",
                  let spec = CenterArtwork.artwork[kind], let scale = row["scale"]?.intValue, (1...2).contains(scale),
                  row["role"] == .string("final"), row["format"] == .string("webp"),
                  let bytes = row["bytes"]?.intValue, (1...spec.limit).contains(bytes),
                  row["width"]?.intValue == spec.width * scale,
                  row["height"]?.intValue == spec.height * scale else { throw Self.failure }
            let key = (png,kind,scale)
            // The only supported role is final. Strict order rejects repeated
            // keys, including conflicting mappings for one original.
            if let previous, previous >= key { throw Self.failure }
            previous = key
            let size = (bytes,spec.width * scale,spec.height * scale)
            if let known = sizes[digest], known != size { throw Self.failure }
            sizes[digest] = size
            files[Key(png:png,kind:kind,scale:scale)] = row
        }
        self.files = files
        self.content = content
    }

    public func file(png: String, kind: String, scale: Int) -> ComponentJSON? {
        files[Key(png:png,kind:kind,scale:scale)]
    }
}
