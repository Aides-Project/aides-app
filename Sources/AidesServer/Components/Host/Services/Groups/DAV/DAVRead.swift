import Foundation

/// Only host-generated read requests. Never accept an XML fragment or URL
/// from an operation, a manifest or a data provider.
enum DAVRead: Sendable {
    case find(depth: Int)
    case scheduling
    case calendar(start: String, end: String)
    case contacts(text: String)
    case multiget(names: [String])
    case sync(token: String?)

    static let root = ["remote.php", "dav"]
    private static let namespaces = """
    xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:a="urn:ietf:params:xml:ns:carddav" xmlns:oc="http://owncloud.org/ns"
    """

    static func checkSegment(_ name: String) throws {
        guard (1...255).contains(name.utf8.count), name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet(charactersIn:"/\\;:?#").union(.controlCharacters)) == nil,
              name.range(of:"%[0-9a-fA-F]{2}", options:.regularExpression) == nil,
              !name.unicodeScalars.contains(where:{ $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint })
        else { throw ComponentAdapterError.denied }
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of:"&",with:"&amp;")
            .replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
    }

    static func checkToken(_ token: String) throws {
        // RFC 6578 opaque URI. Do not normalize, log, dereference or use as a path.
        guard (1...4096).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              token.wholeMatch(of: /[A-Za-z][A-Za-z0-9+.-]*:.+/) != nil,
              let parts = URLComponents(string:token, encodingInvalidCharacters:false),
              parts.user == nil, parts.password == nil, parts.fragment == nil
        else { throw ComponentAdapterError.invalid }
    }

    private static func checkRange(_ start: String, _ end: String) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT:0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        guard start.utf8.count == 16, end.utf8.count == 16,
              let from = formatter.date(from:start), let to = formatter.date(from:end),
              formatter.string(from:from) == start, formatter.string(from:to) == end,
              to > from, to.timeIntervalSince(from) <= 366 * 86400 else { throw ComponentAdapterError.invalid }
    }

    func plan(on endpoint: ServiceEndpoint, path: [String], action: String,
              headers: [String:String], profile: String) throws -> ServicePlan {
        let denied = ComponentAdapterError.denied
        guard headers.isEmpty, endpoint.scheme == "https", path.starts(with:Self.root),
              ["read", "refresh", "create", "update", "delete"].contains(action),
              ["nextcloud", "caldav", "carddav"].contains(profile) else { throw denied }
        for part in path { try Self.checkSegment(part) }
        let namespaces = Self.namespaces
        let metadata = "<d:getetag/><d:resourcetype/><d:getlastmodified/><d:getcontenttype/><d:getcontentlength/>"
            + (profile == "nextcloud" ? "<oc:fileid/><oc:permissions/>" : "")
        func body(_ xml: String, depth: Int, method: String = "REPORT") -> ServicePlan {
            ServicePlan(method:method, headers:["depth":String(depth), "content-type":"application/xml; charset=utf-8",
                                                "accept":"application/xml, text/xml"], body:Data(xml.utf8), mutating:false)
        }
        switch self {
        case .scheduling:
            guard profile == "caldav", path.count == 5 else { throw denied }
            let properties: String
            if path[2] == "calendars" {
                properties = "<d:current-user-principal/><d:owner/><d:resourcetype/><d:current-user-privilege-set/>"
            } else if path[2] == "principals", path[3] == "users" {
                properties = "<c:calendar-home-set/><c:calendar-user-address-set/>"
            } else { throw denied }
            return body("<d:propfind \(namespaces)><d:prop>\(properties)</d:prop></d:propfind>",
                        depth:0, method:"PROPFIND")
        case .find(let depth):
            guard depth == 0 || depth == 1 else { throw denied }
            let extra: String
            if path == Self.root {
                guard depth == 0 else { throw denied }
                extra = "<d:current-user-principal/>"
            } else if path[2] == "principals" {
                guard depth == 0, profile != "nextcloud" else { throw denied }
                extra = profile == "caldav" ? "<c:calendar-home-set/>" : "<a:addressbook-home-set/>"
            } else {
                extra = metadata + "<d:displayname/><d:current-user-privilege-set/><d:sync-token/>"
            }
            return body("<d:propfind \(namespaces)><d:prop>\(extra)</d:prop></d:propfind>", depth:depth, method:"PROPFIND")
        case .calendar(let start, let end):
            guard profile == "caldav" else { throw denied }
            try Self.checkRange(start,end)
            return body("""
            <c:calendar-query \(namespaces)><d:prop><d:getetag/></d:prop>
            <c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">
            <c:time-range start="\(start)" end="\(end)"/>
            </c:comp-filter></c:comp-filter></c:filter></c:calendar-query>
            """,depth:1)
        case .contacts(let text):
            guard profile == "carddav", (1...256).contains(text.utf8.count),
                  !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  text.rangeOfCharacter(from:.controlCharacters) == nil else { throw denied }
            let match = "<a:text-match match-type=\"contains\">\(Self.escape(text))</a:text-match>"
            // Request only the two fields shown in search. Full cards require a selected multiget.
            return body("""
            <a:addressbook-query \(namespaces)><d:prop><d:getetag/><a:address-data>
            <a:prop name="FN"/><a:prop name="ORG"/></a:address-data></d:prop>
            <a:filter test="anyof"><a:prop-filter name="FN">\(match)</a:prop-filter>
            <a:prop-filter name="ORG">\(match)</a:prop-filter></a:filter></a:addressbook-query>
            """,depth:1)
        case .multiget(let names):
            guard profile != "nextcloud", (1...50).contains(names.count), Set(names).count == names.count else {
                throw denied
            }
            let target = profile == "caldav" ? "c:calendar-multiget" : "a:addressbook-multiget"
            let fields = profile == "caldav" ? "<c:schedule-tag/><c:calendar-data/>" : "<a:address-data/>"
            let hrefs = try names.map { name in
                try Self.checkSegment(name)
                let href = try endpoint.url(segments:path + [name]).path(percentEncoded:true)
                return "<d:href>\(Self.escape(href))</d:href>"
            }.joined()
            return body("<\(target) \(namespaces)><d:prop><d:getetag/>\(fields)</d:prop>\(hrefs)</\(target)>",depth:0)
        case .sync(let token):
            guard action == "refresh" else { throw denied }
            if let token { try Self.checkToken(token) }
            return body("""
            <d:sync-collection \(namespaces)><d:sync-token>\(Self.escape(token ?? ""))</d:sync-token>
            <d:sync-level>1</d:sync-level><d:prop>\(metadata)<d:current-user-privilege-set/></d:prop></d:sync-collection>
            """,depth:0)
        }
    }
}
