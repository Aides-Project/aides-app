import Foundation

struct DAVMissing: Error {}

extension ServiceInstance {
    /// Collection links may omit the final slash. Compare the decoded bytes
    /// to avoid treating canonically equivalent, distinct UIDs as identical.
    func matchesDAV(_ field: String?, path: [String]) throws -> Bool {
        guard let field, let actual = try? resolve(field) else { return false }
        let expected = try endpoint.url(segments: path).path(percentEncoded: false)
        let returned = actual.path(percentEncoded: false)
        return returned.utf8.elementsEqual(expected.utf8) || returned.utf8.elementsEqual((expected + "/").utf8)
    }
}

struct DAVRow: Sendable {
    let path: [String]
    let url: URL
    let status: Int?
    fileprivate(set) var properties: [String:String] = [:]
    fileprivate(set) var failures: [String:Int] = [:]
    fileprivate(set) var privileges = Set<String>()
    fileprivate(set) var calendarUserHrefs: [String]?

    var name: String { path.last ?? "" }
    var etag: String? { properties["getetag"].flatMap { Self.strong($0) ? $0 : nil } }

    static func strong(_ tag: String) -> Bool {
        tag.utf8.count <= 512 && tag.wholeMatch(of: /"[\x21\x23-\x7E]+"/) != nil
    }

    func requireReadable() throws {
        if status == 403 || status == 401 || failures.values.contains(403) || failures.values.contains(401) {
            throw ComponentAdapterError.denied
        }
        guard status == nil, failures.values.allSatisfy({ $0 == 404 }) else {
            throw ComponentAdapterError.invalid
        }
    }

    var canRead: Bool {
        let granted = privileges.contains("all") || privileges.contains("read")
        // Nextcloud files can expose oc:permissions instead of WebDAV ACLs.
        // G is readable. R means shareable, and never grants a read.
        guard path.starts(with:DAVRead.root + ["files"]), let flags = properties["permissions"] else { return granted }
        guard flags.wholeMatch(of: /[A-Z]{1,32}/) != nil, flags.contains("G") else { return false }
        return granted || failures["current-user-privilege-set"] == 404
    }
    var canCreate: Bool { canWrite || privileges.contains("bind") }
    var canUpdate: Bool { canWrite || privileges.contains("write-content") }
    var canDelete: Bool { canWrite || privileges.contains("unbind") }
    private var canWrite: Bool { privileges.contains("all") || privileges.contains("write") }

    fileprivate mutating func apply(_ propstat: DAVElement, site: ServiceInstance) throws {
        let code = try propstat.one("d:status").status()
        guard code == 200 || code >= 400 else { throw ComponentAdapterError.invalid }
        let known: Set<String> = [
            "d:displayname", "d:getetag", "d:getlastmodified", "d:getcontentlength", "d:getcontenttype",
            "d:resourcetype", "d:current-user-principal", "d:current-user-privilege-set", "d:sync-token",
            "c:calendar-home-set", "a:addressbook-home-set", "oc:fileid", "oc:permissions", "c:calendar-data", "a:address-data",
            "c:schedule-tag", "d:owner", "c:calendar-user-address-set"
        ]
        let fields = try propstat.one("d:prop").group()
        guard !(code == 401 || code == 403) || fields.contains(where:{ known.contains($0.key) }) else {
            throw ComponentAdapterError.denied
        }
        for property in fields where known.contains(property.key) {
            let name = String(property.key.split(separator:":")[1])
            guard failures[name] == nil, properties[name] == nil,
                  name != "calendar-user-address-set" || calendarUserHrefs == nil
            else { throw ComponentAdapterError.invalid }
            if code != 200 { failures[name] = code; continue }
            let text: String
            switch name {
            case "resourcetype":
                let parts = try property.group()
                let types = Set(parts.map(\.key))
                if parts.isEmpty { text = "" }
                else if types == ["d:collection"] { text = "collection" }
                else if types == ["d:collection", "c:calendar"] { text = "calendar" }
                else if types == ["d:collection", "a:addressbook"] { text = "addressbook" }
                else { text = "unsupported" }
            case "current-user-privilege-set":
                for privilege in try property.group() where privilege.key == "d:privilege" {
                    let entries = try privilege.group()
                    guard entries.count == 1, try entries[0].scalar().isEmpty else {
                        throw ComponentAdapterError.invalid
                    }
                    if entries[0].key.hasPrefix("d:") { privileges.insert(String(entries[0].key.dropFirst(2))) }
                }
                text = privileges.sorted().joined(separator:" ")
            case "calendar-user-address-set":
                let links = try property.group()
                guard links.count <= 64, links.allSatisfy({ $0.key == "d:href" }) else {
                    throw ComponentAdapterError.invalid
                }
                calendarUserHrefs = try links.map { try $0.scalar() }
                continue
            case "current-user-principal", "owner", "calendar-home-set", "addressbook-home-set":
                guard try property.group().count == 1 else { throw ComponentAdapterError.invalid }
                let href = try property.one("d:href").scalar()
                text = try site.resolve(href, relativeTo:url).absoluteString
            default:
                text = try property.scalar()
            }
            properties[name] = text
        }
    }
}

struct DAVPage: Sendable {
    let rows: [DAVRow]
    let token: String?

    static func parse(response: ServiceResponse, endpoint: ServiceEndpoint,
                      path: [String], depth: Int, collection: Bool = true) throws -> Self {
        guard response.status == 207 else {
            if response.status == 404 { throw DAVMissing() }
            try response.requireSuccess()
            throw ComponentAdapterError.invalid
        }
        let document = try DAVElement.parse(response.body)
        guard document.key == "d:multistatus", depth == 0 || depth == 1,
              try document.group().allSatisfy({ ["d:response", "d:responsedescription", "d:sync-token"].contains($0.key) })
        else { throw ComponentAdapterError.invalid }
        let tokens = document.elements("d:sync-token")
        guard tokens.count <= 1 else { throw ComponentAdapterError.invalid }
        let site = try ServiceInstance(endpoint:endpoint)
        let base = try endpoint.url(segments:path, trailingSlash:collection)
        let prefix = try endpoint.url().path(percentEncoded:false).split(separator:"/").count
        var seen = Set<[String]>()
        var result = [DAVRow]()
        for entry in document.elements("d:response") {
            guard try entry.group().allSatisfy({
                ["d:href","d:propstat","d:status","d:error","d:responsedescription"].contains($0.key)
            }) else { throw ComponentAdapterError.invalid }
            let href = try entry.one("d:href").scalar()
            let url = try site.resolve(href, relativeTo:base)
            let parts = url.path(percentEncoded:false).split(separator:"/").dropFirst(prefix).map(String.init)
            guard parts.starts(with:path, by:{ $0.utf8.elementsEqual($1.utf8) }), parts.count <= path.count + depth,
                  seen.insert(parts).inserted, result.count < 2049 else { throw ComponentAdapterError.invalid }
            let status = entry.elements("d:status")
            let groups = entry.elements("d:propstat")
            let code = try status.first?.status()
            guard status.count <= 1, status.isEmpty != groups.isEmpty,
                  code == 507 || entry.elements("d:error").isEmpty else { throw ComponentAdapterError.invalid }
            var row = DAVRow(path:parts, url:url, status:code)
            for group in groups { try row.apply(group, site:site) }
            // Reject duplicate properties before dropping an unusable optional
            // version. A malformed tag cannot authorize a scheduling change.
            if let tag = row.properties["schedule-tag"], !DAVRow.strong(tag) {
                row.properties.removeValue(forKey: "schedule-tag")
            }
            result.append(row)
        }
        return Self(rows:result, token:try tokens.first?.scalar())
    }
}
