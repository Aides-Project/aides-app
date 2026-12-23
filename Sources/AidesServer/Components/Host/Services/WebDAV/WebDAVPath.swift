import AidesCore
import Foundation

/// All paths on the connector boundary are decoded, relative names. Never
/// resolve a user or DAV response string as a relative URL.
struct WebDAVPath: Sendable, Equatable {
    let parts: [String]
    var text: String { parts.joined(separator: "/") }
    var name: String { parts.last ?? "" }

    init(_ text: String, root: Bool = false) throws {
        if root && text.isEmpty { parts = []; return }
        let names = text.components(separatedBy: "/")
        guard names.count <= 64, text.utf8.count <= 2048,
              names.allSatisfy({ name in
                  !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
                  name.rangeOfCharacter(from: CharacterSet(charactersIn: "\\:;?#").union(.controlCharacters)) == nil &&
                  name.range(of: "%[0-9a-fA-F]{2}", options: .regularExpression) == nil &&
                  !name.unicodeScalars.contains { $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint }
              }) else { throw ComponentAdapterError.invalid }
        parts = names
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.utf8.elementsEqual(rhs.text.utf8) }

    func checked(_ results: [ServiceDAVItem], on endpoint: ServiceEndpoint, depth: Int) throws
        -> (selfItem: WebDAVEntry, children: [WebDAVEntry]) {
        guard depth == 0 || depth == 1 else { throw ComponentAdapterError.invalid }
        let base = try endpoint.url().path(percentEncoded: false).split(separator: "/").map(String.init)
        var seen = Set<String>(), own: WebDAVEntry?
        var children = [WebDAVEntry]()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let iso = ISO8601DateFormatter()
        for item in results {
            let segments = item.url.path(percentEncoded: false).split(separator: "/").map(String.init)
            guard segments.starts(with: base + parts, by: { $0.utf8.elementsEqual($1.utf8) }),
                  segments.count <= base.count + parts.count + depth else { throw ComponentAdapterError.invalid }
            let path = try WebDAVPath(segments.dropFirst(base.count).joined(separator: "/"), root: true)
            guard seen.insert(path.text).inserted else { throw ComponentAdapterError.invalid }
            let row = WebDAVEntry(item, path: path, formatter: formatter, iso: iso)
            if path == self { own = row } else { children.append(row) }
        }
        guard let own else { throw ComponentAdapterError.invalid }
        return (own, children)
    }
}

struct WebDAVEntry: Sendable {
    let path: WebDAVPath
    let kind: String
    let size: Int
    let etag: String
    let modified: String
    let code: Int
    let detail: String
    var usable: Bool { kind != "error" }
    var partial: Bool { !usable || code != 200 }

    static func strong(_ tag: String) -> Bool {
        (2...512).contains(tag.utf8.count) && tag.first == "\"" && tag.last == "\"" &&
            tag.utf8.dropFirst().dropLast().allSatisfy { $0 == 33 || (35...126).contains($0) }
    }

    init(_ item: ServiceDAVItem, path: WebDAVPath, formatter: DateFormatter, iso: ISO8601DateFormatter) {
        self.path = path
        let props = item.properties
        let type = props["resourcetype"]
        if item.status != nil { kind = "error" }
        else if type == "collection" { kind = "folder" }
        else if type == "", !item.url.hasDirectoryPath { kind = "file" }
        else { kind = "error" }
        size = props["getcontentlength"].flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } ?? -1
        etag = props["getetag"].flatMap { Self.strong($0) ? $0 : nil } ?? ""
        modified = props["getlastmodified"].flatMap(formatter.date).map(iso.string) ?? ""
        // Missing optional properties (common on collections) are different
        // from an unreadable item or an explicit refusal of a property.
        let failures = item.failures.filter { $0.key == "resourcetype" || $0.value != 404 }
        let status = item.status ?? failures["resourcetype"] ?? failures.values.max()
        code = kind == "error" && (status ?? 0) < 400 ? 500 : (status ?? 200)
        detail = failures.keys.sorted().map { "\($0) \(failures[$0]!)" }.joined(separator: ", ")
    }

    var row: CJ {
        .object(["name":.string(path.name), "path":.string(path.text), "kind":.string(kind),
                 "etag":.string(etag), "modified":.string(modified), "size":.int(size),
                 "code":.int(code), "detail":.string(detail)])
    }
}
