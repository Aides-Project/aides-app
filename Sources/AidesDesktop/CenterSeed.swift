import AidesCore
import Darwin
import Foundation

extension DesktopResources {
    static let seedDirectory = root?.appending(component: "ComponentArtworkSeed", directoryHint: .isDirectory)

    static func bundledImage(for reference: ImageReference) -> URL? {
        guard reference.policy != .memoryOnly, reference.isCurrent else { return nil }
        // ImageReference restricts both parts. ImageStore opens beneath root
        // without following links and checks the actual bytes against the digest.
        return seedDirectory?.appending(components: "assets", reference.digest + "." + reference.format.rawValue)
    }
}

/// Read-only display hints. CenterMedia must match the current signed catalog
/// and authorized session before using even a single record or image.
struct CenterSeed: Sendable {
    let index: ComponentJSON
    let artwork: CenterArtworkIndex?

    // Lazily decode only when requested, once per language, off the main actor.
    private static let english = read(locale: "en", directory: DesktopResources.seedDirectory)
    private static let chinese = read(locale: "zh", directory: DesktopResources.seedDirectory)

    @concurrent static func load(locale: String) async -> CenterSeed? {
        guard !Task.isCancelled else { return nil }
        switch locale {
        case "en": return english
        case "zh": return chinese
        default: return nil
        }
    }

    static func read(locale: String, directory: URL?) -> CenterSeed? {
        guard ["en", "zh"].contains(locale), let directory else { return nil }
        func bytes(_ name: String, limit: Int) -> Data? {
            let raw = directory.appending(component: name + ".json").path
            // Normalize only the standard Darwin aliases before refusing symlinks.
            let path = raw.hasPrefix("/tmp/") || raw.hasPrefix("/var/") ? "/private" + raw : raw
            let file = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard file >= 0 else { return nil }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0, info.st_size <= limit else { return nil }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            guard let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size else { return nil }
            return data
        }
        let fields: Set<String> = ["id", "repositoryID", "ownerID", "version", "commit", "digest", "minAidesVersion",
                                   "name", "englishName", "summary", "assets"]
        guard let data = bytes(locale, limit: 2 << 20),
              let index = try? ComponentJSONDocument.decode(data, path: "seed", maxDepth: 10, unsignedIntegersOnly: true),
              index["schemaVersion"] == .number(1), index["locale"] == .string(locale),
              index.objectValue?.count == 6, let entries = index["entries"]?.arrayValue,
              entries.allSatisfy({ $0.objectValue.map { Set($0.keys) == fields } == true }),
              ["features", "daily", "topics"].allSatisfy({ index[$0]?.arrayValue != nil }) else { return nil }
        let artwork = bytes("artwork", limit: CenterArtworkIndex.limit).flatMap { try? CenterArtworkIndex(data: $0) }
        return CenterSeed(index: index, artwork: artwork)
    }
}
