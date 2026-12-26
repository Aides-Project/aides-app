import AidesCore
import Foundation

/// The existing WebDAV transfer engine still owns approval, staging, size
/// limits and read-back. Only the authenticated connection chooses the UID.
enum GroupX03a: ServiceAdapter {
    static let origin = "https://nextcloud.invalid"
    static let routes: [ServiceRoute] = WebDAVService.routes.map { prior in
        let metadata = ["browse", "inspect"].contains(prior.operation)
        let uses: Set<DataPurpose> = switch prior.operation {
        case "refresh": [.display, .automation, .storage]
        case "download": [.display, .storage]
        case "browse", "inspect": [.display, .localModel]
        default: [.display]
        }
        return ServiceRoute(profile: "nextcloud", operation: prior.operation, action: prior.action, origin: origin,
            endpoint: .bound, methods: ["appPassword"], scopes: prior.scopes,
            callers: metadata ? prior.callers : prior.callers.subtracting(["agent"]), inputs: prior.inputs,
            optionalScopes: metadata ? ["dav.agent", "dav.local"] : [], uses: uses)
    } + [
        ServiceRoute(profile: "nextcloud", operation: "versions", action: "read", origin: origin,
            endpoint: .bound, methods: ["appPassword"], scopes: ["dav.list", "dav.versions"],
            callers: ["view"], inputs: ["path", "etag"], uses: [.display])
    ]

    static func review(_ request: HostRequest) async throws -> String? {
        guard request.profile == "nextcloud",
              let route = routes.first(where: { request.operation["id"] == .string($0.operation) }) else {
            throw ComponentAdapterError.denied
        }
        let client = try await WebDAVClient(route.authorize(request, transport: .init()))
        switch route.operation {
        case "upload", "replace": return try await client.uploadReview()
        case "move", "copy", "mkdir": return try client.changesReview()
        default: return nil
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await WebDAVService.execute(session)
    }
}

struct NextcloudFiles: Sendable {
    let dav: DAVClient
    let root: NextcloudRoot

    init(_ session: ServiceSession) throws {
        var route = session.route
        let request = session.request
        // A staged copy is temporary. Persisting it requires separate review
        // and a live storage grant at the local save operation.
        if route.operation == "download" { route.uses.remove(.storage) }
        try route.requireSelectedPurposes(request.purposeGrant, caller: request.caller, localModel: request.localModel)
        let account = try session.principal()
        guard account.entry == "nextcloud", account.origin == GroupX03a.origin,
              let selector = request.selector, request.settings["resources"] == .array([.string(selector)]),
              request.input["resource"] == nil,
              request.caller != "agent" || request.localModel == true && ["browse","inspect"].contains(route.operation)
        else { throw ComponentAdapterError.denied }
        dav = try DAVClient(session)
        root = try NextcloudRoot(uid: account.subject, selector: selector)
    }

    func rows(_ target: WebDAVPath, depth: Int) async throws -> [DAVRow] {
        do {
            return try await dav.find(path: root.parts + target.parts, depth: depth,
                                      collection: depth == 1 || target.parts.isEmpty)
        } catch is DAVMissing {
            throw try WebDAVFailure(ServiceResponse(status: 404, headers: [:], body: Data()))
        }
    }

    func checked(_ target: WebDAVPath, depth: Int) async throws -> (selfItem: WebDAVEntry, children: [WebDAVEntry]) {
        let records = try await rows(target, depth: depth)
        let base = try dav.site.endpoint.url(segments: root.parts, trailingSlash: true)
        let endpoint = try dav.site.endpoint.sharingPeer(at: base.absoluteString)
        let items = records.map { row -> ServiceDAVItem in
            let unreadable = !row.canRead
            return ServiceDAVItem(url: row.url, status: row.status ?? (unreadable ? 403 : nil),
                                  properties: unreadable ? [:] : row.properties, failures: row.failures)
        }
        let result = try target.checked(items, on: endpoint, depth: depth)
        guard result.selfItem.usable else { throw ComponentAdapterError.denied }
        return result
    }

    /// Check the destination parent for all creation operations. Moves
    /// additionally require removal rights on the original parent.
    func requireParent(_ path: WebDAVPath, movingFrom: Bool = false) async throws {
        let parent = try WebDAVPath(path.parts.dropLast().joined(separator: "/"), root: true)
        let candidates = try await rows(parent, depth: 0)
        guard let folder = candidates.first, folder.properties["resourcetype"] == "collection",
              folder.canRead else {
            throw ComponentAdapterError.denied
        }
        try folder.requireReadable()
        let aclUnavailable = folder.failures["current-user-privilege-set"] == 404
        if movingFrom {
            // When DAV ACLs are unavailable the selected item's V/N flags
            // are checked below. D on this parent refers to the folder itself.
            guard folder.canDelete || aclUnavailable else { throw ComponentAdapterError.denied }
        } else {
            let flag: Character = dav.session.route.operation == "mkdir" ? "K" : "C"
            guard Self.allows(folder, acl: folder.canCreate, flag: flag) else { throw ComponentAdapterError.denied }
        }
    }

    /// If both grant formats are present they must agree. Only an explicit
    /// missing ACL property permits fallback to the Nextcloud-specific flags.
    static func allows(_ row: DAVRow, acl: Bool, flag: Character) -> Bool {
        guard row.canRead else { return false }
        if let flags = row.properties["permissions"] {
            return flags.contains(flag) && (acl || row.failures["current-user-privilege-set"] == 404)
        }
        return acl
    }

    func selected(_ path: WebDAVPath, etag: String, forUpdate: Bool = false) async throws -> String {
        let candidates = try await rows(path, depth: 0)
        guard let file = candidates.first, file.properties["resourcetype"] == "",
              file.canRead, !forUpdate || Self.allows(file, acl: file.canUpdate, flag: "W") else {
            throw ComponentAdapterError.denied
        }
        try file.requireReadable()
        if dav.session.route.operation == "move" {
            let destination = try WebDAVPath(dav.session.request.input.field("destination"))
            let rename = destination.parts.dropLast().elementsEqual(path.parts.dropLast(), by: { $0.utf8.elementsEqual($1.utf8) })
            if let flags = file.properties["permissions"] {
                guard flags.contains(rename ? "N" : "V") else { throw ComponentAdapterError.denied }
            } else if file.failures["current-user-privilege-set"] == 404 {
                throw ComponentAdapterError.denied
            }
        }
        return try Self.selection(file, etag: etag, draft: dav.session.request.input)
    }

    static func selection(_ file: DAVRow, etag: String, draft: CJ) throws -> String {
        guard let id = file.properties["fileid"], id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil,
              let fresh = file.etag else { throw ComponentAdapterError.conflict }
        let original = SyncDraft(id: id, baseVersion: etag, content: draft)
        _ = try original.compare(remote: .object(["id": .string(id)]), version: fresh).requireStrongETag()
        return id
    }
}
