import Foundation

/// Derived twice, once from the host adapter's actual reply and once by the
/// native page. Never interpret a package field, title or markdown as a URL.
package struct ServiceLinks: Sendable {
    package enum Source: Sendable { case zoom, sec, worldBank, canva, books, googleOffice, googleCalendar, outlookCalendar, toggl, group }
    package let source: Source
    package let readOnly: Bool
    package let destinations: [ComponentDestination]
    package private(set) var group: GroupServiceLinks?
    private var selectedResource: String?

    /// Private URLs are consumed by native controls before a page's editor,
    /// field expressions, selection or clipboard can see the result.
    package static func privateOutput(_ operation: ComponentJSON) -> Bool {
        guard let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["capability"] == .string("service"), let id = operation["id"]?.stringValue
        else { return false }
        switch execution["profile"]?["id"]?.stringValue {
        case "zoom": return id == "join"
        case "googledocs", "googlesheets", "googleslides", "googlecalendar", "outlookcalendar", "toggl": return id == "open"
        case "canva": return ["inspect", "generate", "copy", "commit", "create"].contains(id)
        case let profile?: return GroupServiceLinks.privateOutput(profile, id)
        case nil: return false
        }
    }

    package init?(operation: ComponentJSON, result: ComponentJSON, resources: [String] = []) {
        guard let id = operation["id"]?.stringValue,
              let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["version"]?.intValue == 1, execution["capability"] == .string("service"),
              let profile = execution["profile"]?["id"]?.stringValue,
              let action = execution["action"]?.stringValue else { return nil }
        readOnly = action == "read"
        let raw: [String]
        switch (profile, id, action) {
        case ("googlecalendar", "open", "read"), ("outlookcalendar", "open", "read"), ("toggl", "open", "read"):
            guard operation["connection"] == .string(profile), operation["availability"] == .array([.string("view")]),
                  operation["resources"]?.arrayValue?.count == 1, resources.count == 1,
                  let selection = resources.first, result.objectValue?.count == 2,
                  let item = result["id"]?.stringValue, let link = result["link"]?.stringValue else { return nil }
            if profile == "googlecalendar" {
                guard Self.googleEvent(item, calendar: selection, link: link) else { return nil }
                source = .googleCalendar
            } else if profile == "outlookcalendar" {
                guard selection.wholeMatch(of: /[A-Za-z0-9_+=-]{1,512}/) != nil,
                      item.utf8.count <= 512, item.wholeMatch(of: /[A-Za-z0-9_-]+={0,2}/) != nil else { return nil }
                let path = "/calendar/item/" + item.replacingOccurrences(of: "=", with: "%3D")
                guard link == "https://outlook.live.com" + path ||
                      link == "https://outlook.office365.com" + path else { return nil }
                source = .outlookCalendar
            } else {
                guard item == selection, Self.timerSelection(item), link == "https://track.toggl.com/timer" else { return nil }
                source = .toggl
            }
            selectedResource = selection
            raw = [link]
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
        default:
            guard readOnly, let reviewed = GroupServiceLinks(operation: operation, profile: profile,
                id: id, result: result, resources: resources) else { return nil }
            let approved = reviewed.destinations
            guard (1...64).contains(approved.count) else { return nil }
            group = reviewed
            source = .group
            destinations = approved
            return
        }
        let links = raw.compactMap(ComponentDestination.init)
        guard !links.isEmpty, links.count == raw.count, links.count <= 64 else { return nil }
        destinations = links
    }

    package func matches(resource: String?) -> Bool {
        switch source {
        case .googleCalendar, .outlookCalendar, .toggl:
            // A missing request selector can only resolve to the one selected
            // root verified above, as in HostRequest.hostSelector.
            return resource == nil || resource == selectedResource
        case .group: return group?.resource == resource
        case .zoom: return resource == "me"
        case .googleOffice:
            guard let resource, GoogleOfficeFile.valid(resource) else { return false }
            return destinations.first?.url.pathComponents.dropLast().last == resource
        default: return true
        }
    }

    /// The Graph subject is server-only. A personal Microsoft account uses
    /// the consumer tenant. A guest in a work tenant uses that tenant's route.
    package func matchesOutlook(subject: String?) -> Bool {
        guard source == .outlookCalendar, let subject else { return false }
        let parts = subject.components(separatedBy: ":")
        guard parts.count == 2, UUID(uuidString: parts[0])?.uuidString.lowercased() == parts[0],
              parts[1].wholeMatch(of: /[A-Za-z0-9-]{1,128}/) != nil else { return false }
        let personal = parts[0] == "9188040d-6c67-4c5b-b112-36a304b66dad"
        return destinations.first?.domain == (personal ? "outlook.live.com" : "outlook.office365.com")
    }

    private static func googleEvent(_ event: String, calendar: String, link: String) -> Bool {
        guard event.wholeMatch(of: /[A-Za-z0-9_-]{1,512}/) != nil, calendar.utf8.count <= 256,
              calendar.wholeMatch(of: /[a-zA-Z0-9._+#'-]+@[a-zA-Z0-9._-]+/) != nil else { return false }
        let eid = Data((event + " " + calendar).utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return link == "https://www.google.com/calendar/event?eid=" + eid ||
            link == "https://calendar.google.com/calendar/event?eid=" + eid
    }

    private static func timerSelection(_ item: String) -> Bool {
        guard let pair = item.wholeMatch(of: /([1-9][0-9]{0,15})-(0|[1-9][0-9]{0,15})/),
              let workspace = Int(pair.1), let project = Int(pair.2) else { return false }
        return max(workspace, project) <= 9_007_199_254_740_991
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
