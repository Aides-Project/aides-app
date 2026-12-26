import AidesCore
import Foundation

/// Only evaluate the raw object returned by the host's v1/objects/{id} request.
/// Search flags, saved citations and component-supplied URLs cannot grant image access.
enum MetRights {
    /// Host-only provenance, never a client capability. The caller must separately
    /// check its current display grant and fetch a fresh record before reusing bytes.
    struct Preview: Equatable, Sendable {
        let objectID: String
        let url: URL
        let revision: String
        let citation: String

        fileprivate init(objectID: String, url: URL, revision: String, citation: String) {
            self.objectID = objectID
            self.url = url
            self.revision = revision
            self.citation = citation
        }

        func revalidated(with fresh: CJ) -> Bool {
            self == MetRights.preview(fresh, objectID: objectID)
        }
    }

    /// Use the same complete timestamp for detail, favorite and preview.
    static func revision(_ raw: CJ) -> String? {
        guard let revision = raw["metadataDate"]?.stringValue, revision.utf8.count <= 64,
              revision.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z/) != nil,
              (try? Date(revision, strategy: .iso8601)) != nil ||
              (try? Date(revision, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil
        else { return nil }
        return revision
    }

    static func preview(_ raw: CJ, objectID: String) -> Preview? {
        guard let page = objectPage(raw, objectID: objectID),
              let url = imageURL(raw), let revision = revision(raw) else { return nil }
        return Preview(objectID: objectID, url: url, revision: revision,
                       citation: citation(raw, objectID: objectID, page: page, open: true))
    }

    static func evaluate(_ raw: CJ, objectID: String) -> (openImage: Bool, citation: String) {
        if let preview = preview(raw, objectID: objectID) {
            return (true, preview.citation)
        }
        guard let page = objectPage(raw, objectID: objectID) else {
            return (false, "The Metropolitan Museum of Art, New York. Object identity unverified.")
        }
        return (false, citation(raw, objectID: objectID, page: page, open: false))
    }

    private static func citation(_ raw: CJ, objectID: String, page: String, open: Bool) -> String {
        let title = field(raw, "title", 480)
        let work = [
            field(raw, "artistDisplayName", 192),
            title.isEmpty ? "Object \(objectID)" : title,
            field(raw, "objectDate", 96),
            field(raw, "medium", 192)
        ].filter { !$0.isEmpty }.joined(separator: ", ")
        let credit = [
            "The Metropolitan Museum of Art, New York",
            field(raw, "creditLine", 640),
            field(raw, "accessionNumber", 96)
        ].filter { !$0.isEmpty }.joined(separator: ", ")
        let status = open ? "Open Access image (CC0)" : "metadata only, image use unverified"
        return "\(work). \(credit). Basic metadata (CC0). At retrieval, \(status). \(page)"
    }

    private static func objectPage(_ raw: CJ, objectID: String) -> String? {
        guard let id = raw["objectID"]?.intValue, (1...9_999_999_999).contains(id),
              String(id) == objectID else { return nil }
        let page = "https://www.metmuseum.org/art/collection/search/\(objectID)"
        return raw["objectURL"] == .string(page) ? page : nil
    }

    private static func imageURL(_ raw: CJ) -> URL? {
        // Explicitly distinguish an empty rights notice from a missing or ill-typed one.
        guard raw["isPublicDomain"] == .bool(true),
              let notice = raw["rightsAndReproduction"]?.stringValue,
              notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let small = raw["primaryImageSmall"]
        if let small, small != .string("") {
            return approvedURL(small.stringValue, variant: "web-large")
        }
        return approvedURL(raw["primaryImage"]?.stringValue, variant: "original")
    }

    static func approvedURL(_ value: String?, variant: String) -> URL? {
        // Match the literal origin and documented JPEG path before any URL normalization.
        let prefix = "https://images.metmuseum.org/CRDImages/"
        guard variant == "web-large" || variant == "original",
              let value, value.utf8.count <= 512, value.hasPrefix(prefix) else { return nil }
        let parts = value.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].wholeMatch(of: /[a-zA-Z0-9_-]{1,32}/) != nil,
              parts[1] == variant, !parts[2].contains(".."),
              parts[2].wholeMatch(of: /[a-zA-Z0-9_-](?:[a-zA-Z0-9_.()-]|%20)*\.[jJ][pP][eE]?[gG]/) != nil,
              let url = URL(string: value, encodingInvalidCharacters: false), url.absoluteString == value
        else { return nil }
        return url
    }

    // Each field has its own UTF-8 budget so long titles never displace the credit or permalink.
    private static func field(_ raw: CJ, _ key: String, _ bytes: Int) -> String {
        guard let value = raw[key]?.stringValue, value.utf8.count <= 65_536,
              !value.contains("://"), !value.localizedCaseInsensitiveContains("images.metmuseum.org")
        else { return "" }
        let line = value.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard line.utf8.count > bytes else { return line }
        var result = ""
        for character in line {
            guard result.utf8.count + character.utf8.count <= bytes - 3 else { break }
            result.append(character)
        }
        return result + "…"
    }
}
