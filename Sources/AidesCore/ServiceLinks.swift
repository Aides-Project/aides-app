import Foundation

/// Derived twice, once from the host adapter's actual reply and once by the
/// native page. Never interpret a package field, title or markdown as a URL.
package struct ServiceLinks: Sendable {
    package enum Source: Sendable { case zoom, sec, worldBank, canva, books, googleOffice }
    package let source: Source
    package let destinations: [ComponentDestination]

    /// Private URLs are consumed by native controls before a page's editor,
    /// field expressions, selection or clipboard can see the result.
    package static func privateOutput(_ operation: ComponentJSON) -> Bool {
        guard let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["capability"] == .string("service"), let id = operation["id"]?.stringValue
        else { return false }
        switch execution["profile"]?["id"]?.stringValue {
        case "zoom": return id == "join"
        case "googledocs", "googlesheets", "googleslides": return id == "open"
        case "canva": return ["inspect", "generate", "copy", "commit", "create"].contains(id)
        default: return false
        }
    }

    package init?(operation: ComponentJSON, result: ComponentJSON) {
        guard let id = operation["id"]?.stringValue,
              let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["version"]?.intValue == 1, execution["capability"] == .string("service"),
              let profile = execution["profile"]?["id"]?.stringValue,
              let action = execution["action"]?.stringValue else { return nil }
        let raw: [String]
        switch (profile, id, action) {
        case ("zoom", "join", "read"):
            guard result.objectValue?.count == 2, let number = result["id"]?.stringValue,
                  number.wholeMatch(of: /[1-9][0-9]{8,10}/) != nil else { return nil }
            let entry = "https://zoom.us/j/" + number
            guard result["link"] == .string(entry) else { return nil }
            source = .zoom
            raw = [entry]
        case ("sec", "filings", "read"), ("sec", "review", "read"), ("sec", "compare", "read"):
            guard let rows = result[id == "filings" ? "filings" : "facts"]?.arrayValue,
                  rows.count <= 512 else { return nil }
            source = .sec
            raw = rows.compactMap { ComparisonReport.filing($0)?.absoluteString }
        case ("worldbank", "compare", "read"):
            guard let report = ComparisonReport(source: .worldbank, result: result) else { return nil }
            source = .worldBank
            raw = report.indicatorLinks.map(\.absoluteString)
        case ("googledocs", "open", "read"), ("googlesheets", "open", "read"), ("googleslides", "open", "read"):
            guard result.objectValue?.count == 2, let file = result["id"]?.stringValue,
                  GoogleOfficeFile.valid(file) else { return nil }
            let product = profile == "googledocs" ? "document" : profile == "googlesheets" ? "spreadsheets" : "presentation"
            let entry = "https://docs.google.com/" + product + "/d/" + file + "/edit"
            guard result["link"] == .string(entry) else { return nil }
            source = .googleOffice
            raw = [entry]
        case ("googlebooks", "search", "read"), ("googlebookslibrary", "volumes", "read"),
             ("openlibrary", "lookup", "read"):
            guard let items = result["items"]?.arrayValue, items.count <= 64 else { return nil }
            source = .books
            raw = items.compactMap { Self.book($0, openLibrary: profile == "openlibrary") }
        case ("canva", "inspect", "read"), ("canva", "copy", "create"),
             ("canva", "create", "create"), ("canva", "commit", "update"):
            guard let design = result["id"]?.stringValue, design.wholeMatch(of: /D[A-Za-z0-9_-]{10}/) != nil,
                  let link = result["link"]?.stringValue, Self.canva(link, design: design) else { return nil }
            source = .canva
            raw = [link]
        case ("canva", "generate", "create"):
            guard let items = result["items"]?.arrayValue, items.count <= 32 else { return nil }
            source = .canva
            raw = items.compactMap { $0["link"]?.stringValue }
            guard raw.count == items.count, raw.allSatisfy({ Self.canva($0, design: nil) }) else { return nil }
        default: return nil
        }
        let links = raw.compactMap(ComponentDestination.init)
        guard !links.isEmpty, links.count == raw.count, links.count <= 64 else { return nil }
        destinations = links
    }

    package func matches(resource: String?) -> Bool {
        switch source {
        case .zoom: return resource == "me"
        case .googleOffice:
            guard let resource, GoogleOfficeFile.valid(resource) else { return false }
            return destinations.first?.url.pathComponents.dropLast().last == resource
        default: return true
        }
    }

    private static func book(_ item: ComponentJSON, openLibrary: Bool) -> String? {
        let entry: String
        if openLibrary {
            guard let id = item["id"]?.stringValue, id.wholeMatch(of: /OL[0-9]{1,32}[WM]/) != nil else { return nil }
            let collection = id.hasSuffix("W") ? "works" : "books"
            entry = "https://openlibrary.org/" + collection + "/" + id
        } else {
            guard let id = item["volume"]?.stringValue, id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil else { return nil }
            entry = "https://books.google.com/books?id=" + id
        }
        return item["link"] == .string(entry) ? entry : nil
    }

    private static func canva(_ link: String, design: String?) -> Bool {
        if link.wholeMatch(of: #/https://www\.canva\.com/d/[A-Za-z0-9_-]{1,256}/#) != nil { return true }
        guard let design,
              let match = link.wholeMatch(of: #/https://www\.canva\.com/design/(D[A-Za-z0-9_-]{10})/[A-Za-z0-9_-]{1,256}/(?:view|edit)/#)
        else { return false }
        return match.1 == design
    }
}

extension ComponentDestination {
    package var serviceLinkDigest: String { LocalImport.digest(Data(url.absoluteString.utf8)) }
}
