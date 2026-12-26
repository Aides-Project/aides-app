import Foundation

/// Trusted routes additionally check the live selector, scopes and actor before
/// passing any path to this client. UID is never derived from loginName.
struct DAVScope: Sendable {
    let profile: String
    let uid: String
    let home: [String]
    let kind: String

    init(profile: String, uid: String) throws {
        try DAVRead.checkSegment(uid)
        self.profile = profile
        self.uid = uid
        switch profile {
        case "caldav": home = DAVRead.root + ["calendars",uid]; kind = "calendar"
        case "carddav": home = DAVRead.root + ["addressbooks","users",uid]; kind = "addressbook"
        case "nextcloud": home = DAVRead.root + ["files",uid]; kind = "collection"
        default: throw ComponentAdapterError.denied
        }
    }

    func check(_ path: [String], collection: Bool = false, object: Bool = false,
               versions: Bool = false) throws {
        for part in path { try DAVRead.checkSegment(part) }
        if versions, profile == "nextcloud", path.count == 6,
           path.dropLast().elementsEqual(DAVRead.root + ["versions",uid,"versions"], by:{ $0.utf8.elementsEqual($1.utf8) }),
           path[5].wholeMatch(of: /[0-9]{1,20}/) != nil { return }
        guard path.starts(with:home, by:{ $0.utf8.elementsEqual($1.utf8) }) else { throw ComponentAdapterError.denied }
        let relative = path.count - home.count
        if profile == "nextcloud" {
            guard relative <= 64, !object || relative > 0 else { throw ComponentAdapterError.denied }
        } else {
            guard (1...2).contains(relative), !collection || relative == 1, !object || relative == 2 else {
                throw ComponentAdapterError.denied
            }
        }
    }

    func checkWritable(_ path: [String]) throws {
        try check(path,object:true)
        if profile == "carddav" {
            let book = path[home.count].lowercased()
            guard !["system","system-addressbook","z-server-generated--system"].contains(book)
            else { throw ComponentAdapterError.denied }
        }
    }

    func conditions(_ path: [String], action: String, etag: String?) throws -> [String:String] {
        try checkWritable(path)
        if action == "create", etag == nil { return ["if-none-match":"*"] }
        guard action == "update" || (action == "delete" && profile == "caldav"),
              let etag, DAVRow.strong(etag) else { throw ComponentAdapterError.conflict }
        return ["if-match":etag]
    }
}

struct DAVClient: Sendable {
    let session: ServiceSession
    let site: ServiceInstance
    let scope: DAVScope

    init(_ session: ServiceSession) throws {
        let account = try session.principal()
        guard session.route.profile == account.declaration, account.method == "appPassword",
              case .bound = session.route.endpoint else { throw ComponentAdapterError.denied }
        self.session = session
        self.site = try ServiceInstance(endpoint:session.endpoint())
        self.scope = try DAVScope(profile:account.declaration,uid:account.subject)
    }

    func find(path: [String], depth: Int, collection: Bool = true) async throws -> [DAVRow] {
        try scope.check(path,versions:session.route.scopes.contains("dav.versions"))
        let response = try await session.send(.nextcloudDAV(.find(depth:depth)), path:path, trailingSlash:collection)
        // Preserve the remote status and Retry-After for the files UI before
        // generic DAV parsing. Local access checks and DAVMissing stay distinct.
        if scope.profile == "nextcloud", session.route.action == "read",
           [401, 403, 405, 429, 501, 503].contains(response.status) {
            throw try WebDAVFailure(response)
        }
        let page = try DAVPage.parse(response:response,endpoint:site.endpoint,path:path,depth:depth,collection:collection)
        guard page.rows.contains(where:{ $0.path == path }) else { throw ComponentAdapterError.invalid }
        return page.rows
    }

    func discover() async throws -> [DAVRow] {
        try await Self.discover(in:site, profile:scope.profile, uid:scope.uid) { path,depth in
            try await session.send(.nextcloudDAV(.find(depth:depth)), path:path, trailingSlash:true)
        }
    }

    /// Connection setup may run before a selector exists. Never send directly
    /// to any discovered link. Compare bytes and rebuild every approved path.
    static func discover(in site: ServiceInstance, profile: String, uid: String,
                         fetch: @Sendable ([String], Int) async throws -> ServiceResponse) async throws -> [DAVRow] {
        let scope = try DAVScope(profile:profile,uid:uid)
        func read(_ path: [String], depth: Int = 0) async throws -> (DAVRow,[DAVRow]) {
            let response = try await fetch(path,depth)
            let rows = try DAVPage.parse(response:response,endpoint:site.endpoint,path:path,depth:depth).rows
            guard let own = rows.first(where:{ $0.path == path }) else { throw ComponentAdapterError.invalid }
            try own.requireReadable()
            return (own, rows.filter { $0.path != path })
        }
        if profile == "nextcloud" {
            let (root,_) = try await read(scope.home)
            guard root.properties["resourcetype"] == scope.kind, root.canRead else { throw ComponentAdapterError.denied }
            return [root]
        }
        let principal = DAVRead.root + ["principals","users",uid]
        let (root,_) = try await read(DAVRead.root)
        guard try site.matchesDAV(root.properties["current-user-principal"], path: principal)
        else { throw ComponentAdapterError.denied }
        let (account,_) = try await read(principal)
        guard try site.matchesDAV(account.properties[scope.kind + "-home-set"], path: scope.home)
        else { throw ComponentAdapterError.denied }
        let (_,candidates) = try await read(scope.home,depth:1)
        return candidates.filter {
            $0.properties["resourcetype"] == scope.kind && $0.canRead &&
                (try? $0.requireReadable()) != nil && (try? DAVRead.checkSegment($0.name)) != nil
        }
    }

    /// Only the native calendar view needs a scheduling identity. Do not
    /// cache or return it to a widget, agent, or background refresh.
    func calendarAddresses(path: [String]) async throws -> Set<String> {
        guard session.request.caller == "view", session.route.scopes.contains("cal.read") else { return [] }
        return try await DAVSchedule.addresses(in: site, scope: scope, path: path,
            selector: session.request.selector, options: {
                try await session.send(.options, path: path, limit: 65_536, trailingSlash: true)
            }, fetch: { target in
                try await session.send(.nextcloudDAV(.scheduling), path: target, limit: 65_536, trailingSlash: true)
            })
    }

    func report(path: [String], _ query: DAVRead) async throws -> [DAVRow] {
        try scope.check(path,collection:true)
        switch query {
        case .calendar, .contacts, .multiget: break
        default: throw ComponentAdapterError.denied
        }
        let response = try await session.send(.nextcloudDAV(query),path:path,trailingSlash:true)
        let rows = try DAVPage.parse(response:response,endpoint:site.endpoint,path:path,depth:1).rows
        guard rows.allSatisfy({ $0.path.count == path.count + 1 && !$0.url.hasDirectoryPath }) else {
            throw ComponentAdapterError.invalid
        }
        for row in rows { try DAVRead.checkSegment(row.name) }
        if case .multiget(let names) = query {
            guard Set(rows.map { Data($0.name.utf8) }) == Set(names.map { Data($0.utf8) }) else {
                throw ComponentAdapterError.invalid
            }
        }
        return rows
    }

    func put(path: [String], data: Data, etag: String?) async throws -> ServiceResponse {
        guard ["create","update"].contains(session.route.action) else { throw ComponentAdapterError.denied }
        var headers = try scope.conditions(path,action:session.route.action,etag:etag)
        switch scope.profile {
        case "caldav": headers["content-type"] = "text/calendar; charset=utf-8"
        case "carddav": headers["content-type"] = "text/vcard; charset=utf-8"
        default: headers["content-type"] = "application/octet-stream"
        }
        return try await session.send(.put(data),path:path,headers:headers)
    }

    func delete(path: [String], etag: String) async throws -> ServiceResponse {
        guard session.route.action == "delete" else { throw ComponentAdapterError.denied }
        let headers = try scope.conditions(path,action:"delete",etag:etag)
        return try await session.send(.delete,path:path,headers:headers)
    }
}
