import Foundation

/// Public metadata for manual checks only. No URL in a response authorizes installation.
public struct MacRelease: Decodable, Sendable {
    public enum Channel: Sendable {
        case github, production

        public static var current: Self { AidesVersion.current == "0.7.4" ? .github : .production }

        public var latestURL: URL {
            switch self {
            case .github: URL(string: "https://api.github.com/repos/Aides-Project/aides-app/releases/latest")!
            case .production: URL(string: "https://download.aides.dev/macos/latest.json")!
            }
        }

        public var limit: Int { self == .github ? 1024 * 1024 : MacRelease.limit }

        public func update(from data: Data, after installed: String, build: Int, architecture: String,
                           system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws -> Available? {
            guard self == .github else {
                return try MacRelease.parse(data).update(after: installed, build: build, architecture: architecture, system: system)
            }
            guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let tag = release.tag_name
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard !release.draft, !release.prerelease, let next = parts(version) else {
                throw URLError(.cannotParseResponse)
            }
            for name in ["Aides-\(version)-arm64.dmg", "appcast.xml", "SHA256SUMS.txt"] {
                let matches = release.assets.filter { $0.name == name }
                guard matches.count == 1, matches[0].state == "uploaded", matches[0].size > 0 else {
                    throw URLError(.cannotParseResponse)
                }
            }
            // The Releases API has no Sparkle build number. Only offer a link to a newer stable tag.
            guard architecture == "arm64", system.majorVersion >= 15, build > 0,
                  let old = parts(installed), old.lexicographicallyPrecedes(next) else { return nil }
            return Available(version: version, releaseURL: URL(string: "https://github.com/Aides-Project/aides-app/releases/tag/" + tag)!)
        }
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name, state: String
            let size: Int
        }
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Asset]
    }

    public static let limit = 16 * 1024
    public let version: String
    public let build: Int
    private let schemaVersion, sizeBytes: Int
    private let minimumSystemVersion, publishedAt, architecture, filename, sha256: String
    private let downloadURL, checksumsURL, releaseNotesURL: String

    public struct Available: Equatable, Sendable {
        public let version: String
        public let releaseURL: URL
    }

    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= limit, let text = String(data: data, encoding: .utf8),
              !text.contains("\\"), text.matches(of: /"[^"]*"\s*:/).count == 12,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 12 else { throw URLError(.cannotParseResponse) }
        let value = try JSONDecoder().decode(Self.self, from: data)
        let prefix = "https://download.aides.dev/macos/\(value.version)/"
        let format = ISO8601DateFormatter()
        guard value.schemaVersion == 1, supports(installedVersion: value.version),
              (1...9_007_199_254_740_991).contains(value.build),
              (1...9_007_199_254_740_991).contains(value.sizeBytes),
              let date = format.date(from: value.publishedAt), format.string(from: date) == value.publishedAt,
              value.architecture == "arm64",
              let os = parts(value.minimumSystemVersion, count: 2...3), os[0] >= 15,
              value.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              value.filename == "Aides-\(value.version)-arm64.dmg",
              value.downloadURL == prefix + value.filename, value.checksumsURL == prefix + "SHA256SUMS.txt",
              value.releaseNotesURL == "https://aides.dev/changelog/" + value.version
        else { throw URLError(.cannotParseResponse) }
        return value
    }

    public static func supports(installedVersion: String) -> Bool {
        parts(installedVersion) != nil
    }

    private static func parts(_ text: String, count: ClosedRange<Int> = 3...3) -> [Int]? {
        let raw = text.split(separator: ".", omittingEmptySubsequences: false)
        let values = raw.compactMap { Int($0) }
        guard count.contains(raw.count), raw.count == values.count,
              zip(raw, values).allSatisfy({ $1 >= 0 && $1 <= Int(UInt32.max) && String($1) == $0 })
        else { return nil }
        return values
    }

    public func update(after installedVersion: String, build installedBuild: Int, architecture: String,
                       system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Available? {
        guard architecture == self.architecture, installedBuild > 0, build > installedBuild,
              let old = Self.parts(installedVersion), let new = Self.parts(version),
              old.lexicographicallyPrecedes(new),
              let minimum = Self.parts(minimumSystemVersion, count: 2...3),
              ![system.majorVersion,system.minorVersion,system.patchVersion].lexicographicallyPrecedes(minimum)
        else { return nil }
        return Available(version: version, releaseURL: URL(string: "https://aides.dev/download")!)
    }
}
