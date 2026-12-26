import AidesCore
import Foundation

/// A single level, one selector per checkpoint. The host holds drafts until
/// the projection and the live connection grant have both been verified.
extension DAVClient {
    func sync(path: [String], queryVersion: String,
              decode: @Sendable (DAVRow) async throws -> CJ,
              project: @Sendable ([String:CJ]) throws -> CJ) async throws -> CJ {
        guard session.route.action == "refresh", session.request.selector != nil else {
            throw ComponentAdapterError.denied
        }
        try scope.check(path,collection:true)
        let rows = try await find(path:path,depth:0)
        guard let own = rows.first else { throw ComponentAdapterError.invalid }
        try own.requireCollection(scope.kind)
        if let token = own.properties["sync-token"], !token.isEmpty {
            try DAVRead.checkToken(token)
            return try await session.sync(queryVersion:queryVersion,mode:.delta) { cursor in
                let prior = cursor.next ?? cursor.baseline
                let response = try await session.send(.nextcloudDAV(.sync(token:prior)),path:path,trailingSlash:true)
                return try await Self.delta(response,endpoint:site.endpoint,path:path,prior:prior,decode:decode)
            } project: { try project($0) }
        }

        // No advertised collection token. Require a complete depth-one
        // PROPFIND and compare strong child ETags, never infer deletion from
        // an invalid / partial response. This marker is not sent to the server.
        return try await session.syncWithRows(queryVersion:queryVersion,mode:.snapshot) { _,previous in
            let listing = try await find(path:path,depth:1)
            return try await Self.snapshot(listing,collection:own,kind:scope.kind,previous:previous,decode:decode)
        } project: { try project($0) }
    }

    static func delta(_ response: ServiceResponse, endpoint: ServiceEndpoint,
                      path: [String], prior: String?,
                      decode: @Sendable (DAVRow) async throws -> CJ) async throws -> ServiceSyncPage {
        if response.status == 403 {
            // Only the explicit RFC 6578 precondition means token expiry.
            guard prior != nil, let root = try? DAVElement.parse(response.body), root.key == "d:error",
                  let errors = try? root.group(), errors.count == 1,
                  errors[0].key == "d:valid-sync-token", (try? errors[0].scalar()) == ""
            else { throw ComponentAdapterError.denied }
            return .expired
        }
        let page = try DAVPage.parse(response:response,endpoint:endpoint,path:path,depth:1)
        guard let token = page.token else { throw ComponentAdapterError.invalid }
        try DAVRead.checkToken(token)
        var partial = false
        var changes = [SyncChange]()
        for row in page.rows {
            try Task.checkCancellation()
            if row.path == path {
                guard row.status == 507 else { throw ComponentAdapterError.invalid }
                partial = true
                continue
            }
            try DAVRead.checkSegment(row.name)
            if row.status == 404, prior != nil {
                changes.append(.delete(row.name))
            } else {
                try row.requireVersion()
                changes.append(.upsert(row.name,try await decode(row)))
            }
        }
        guard prior != token || (!partial && changes.isEmpty) else { throw ComponentAdapterError.conflict }
        return .page(changes,next:partial ? token : nil,baseline:partial ? nil : token)
    }

    static func snapshot(_ listing: [DAVRow], collection: DAVRow, kind: String, previous: [String:CJ],
                         decode: @Sendable (DAVRow) async throws -> CJ) async throws -> ServiceSyncPage {
        guard let current = listing.first(where:{ $0.path == collection.path }),
              current.etag == collection.etag else { throw ComponentAdapterError.conflict }
        try current.requireCollection(kind)
        var changes = [SyncChange]()
        for row in listing where row.path != collection.path {
            try Task.checkCancellation()
            try DAVRead.checkSegment(row.name)
            try row.requireVersion()
            let value: CJ
            if let index = previous.index(forKey:row.name),
               previous[index].key.utf8.elementsEqual(row.name.utf8),
               let tag = row.etag, previous[index].value["etag"] == .string(tag) {
                value = previous[index].value
            } else {
                value = try await decode(row)
            }
            changes.append(.upsert(row.name,value))
        }
        return .page(changes,next:nil,baseline:"dav-etag-v1")
    }
}

private extension DAVRow {
    func requireCollection(_ kind: String) throws {
        try requireReadable()
        guard properties["resourcetype"] == kind, canRead else { throw ComponentAdapterError.denied }
    }

    func requireVersion() throws {
        try requireReadable()
        guard etag != nil, properties["resourcetype"] != "unsupported",
              (properties["current-user-privilege-set"] == nil && properties["permissions"] == nil) || canRead else {
            throw ComponentAdapterError.invalid
        }
    }
}
