import AidesCore
import Foundation
import os

/// Per-invocation credentials and DNS pin. A single mutation is allowed after
/// approval, except for a bounded Miro layout whose individual position
/// patches require a verified predecessor. Never replay an uncertain dispatch.
struct ServiceSession: Sendable {
    let request: HostRequest
    let route: ServiceRoute
    let transport: ServiceTransport
    private let account: HostAccount?
    private let target: ServiceEndpoint?
    let syncLeases = OSAllocatedUnfairLock(initialState: [UUID:SyncLease]())
    private let credentials = OSAllocatedUnfairLock(initialState: Set<String>())

    func protectCredential(_ secret: String, authorization: String?) {
        credentials.withLock { values in
            values.insert(secret)
            if let basic = authorization, basic.hasPrefix("Basic ") {
                values.insert(String(basic.dropFirst(6)))
                values.insert(secret.replacingOccurrences(of: " ", with: ""))
            }
        }
    }

    private func rejectReflection() throws -> Never {
        // A malformed provider response is not a revocation of the account.
        if route.action == "refresh" { throw SyncCredentialReflection() }
        throw ComponentAdapterError.denied
    }

    func checkProjection(_ result: @autoclosure () throws -> CJ) throws {
        let protected = credentials.withLock { $0 }
        guard !protected.isEmpty else { return }
        let value = try result()
        guard !protected.contains(where: { value.containsCredential($0) }) else { try rejectReflection() }
    }

    private enum Mutation { case none, dispatched, conflict, unknown }
    private let miroSequence: OSAllocatedUnfairLock<MiroSequence>?
    private let mutation = OSAllocatedUnfairLock(initialState: Mutation.none)

    init(_ request: HostRequest, route: ServiceRoute, transport: ServiceTransport,
         account: HostAccount?, endpoint: ServiceEndpoint?) {
        self.request = request
        self.route = route
        self.transport = transport
        self.account = account
        self.target = endpoint
        miroSequence = route.profile == "miro" && route.operation == "move"
            ? OSAllocatedUnfairLock(initialState: MiroSequence()) : nil
    }

    func principal() throws -> HostAccount {
        guard let account else { throw ComponentAdapterError.denied }
        return account
    }

    func endpoint() throws -> ServiceEndpoint {
        guard let target else { throw ComponentAdapterError.denied }
        return target
    }

    var possibleMutation: Bool {
        mutation.withLock { $0 == .dispatched || $0 == .unknown }
    }

    func check() async throws {
        try await request.check()
        if let account, try await request.account() != account { throw ComponentAdapterError.denied }
        let leases = syncLeases.withLock { $0 }
        if !leases.isEmpty {
            let state = await request.store.snapshot()
            for lease in leases.values { try lease.check(in: state) }
        }
        if mutation.withLock({ $0 == .unknown }) { throw ComponentAdapterError.unknown }
    }

    func send(_ command: ServiceCommand, path: [String], query: [URLQueryItem] = [],
              headers: [String: String] = [:], limit: Int = 2_097_152,
              trailingSlash: Bool = false, wikipediaLanguage: String? = nil) async throws -> ServiceResponse {
        guard request.caller != "widget" else { throw ComponentAdapterError.unavailable }
        var endpoint = try endpoint()
        // The HubSpot grant is restricted to the interactive MCP transport.
        // Reject before reading credentials, including aliased destinations.
        guard route.profile != HubSpotReview.id, account?.entry != HubSpotReview.id,
              account?.declaration != HubSpotReview.id, endpoint.host != "mcp.hubspot.com" else {
            throw ComponentAdapterError.denied
        }
        if let language = wikipediaLanguage {
            guard route.profile == "wikipedia", case .publicAPI = route.endpoint,
                  request.input["language"] == .string(language) else { throw ComponentAdapterError.denied }
            endpoint = try PublicCatalog.wikipedia(language, base: endpoint)
        }
        if route.profile == "trakt" {
            guard case .official(TraktHTTP.api) = route.endpoint, route.origin == TraktHTTP.api,
                  try principal().method == "oauth", !trailingSlash else { throw ComponentAdapterError.denied }
            switch command {
            case .get: break
            case .traktUndo(let id):
                guard route.operation == "undo", request.input["play"] == .string(String(id)),
                      request.caller == "view", query.isEmpty
                else { throw ComponentAdapterError.denied }
            case .post:
                let resource = try endpoint.url(segments: path).path(percentEncoded: true)
                guard TraktHTTP.writes[resource]?.operation == route.operation,
                      request.caller == "view", query.isEmpty
                else { throw ComponentAdapterError.denied }
            default: throw ComponentAdapterError.denied
            }
        }
        switch command {
        case .dropboxDownload, .dropboxUpload:
            guard route.profile == "dropbox", route.origin == "https://api.dropboxapi.com",
                  endpoint.authority == "api.dropboxapi.com", !endpoint.privateNetwork,
                  query.isEmpty, !trailingSlash, try principal().method == "oauth" else {
                throw ComponentAdapterError.denied
            }
            endpoint = try ServiceEndpoint(official: "https://content.dropboxapi.com")
        case .bloggerPublish:
            guard route.profile == "blogger", route.action == "update", request.caller == "view",
                  route.origin == "https://www.googleapis.com", case .official(route.origin) = route.endpoint,
                  route.scopes == ["read", "write"], try principal().method == "oauth", !trailingSlash else {
                throw ComponentAdapterError.denied
            }
            try GroupHTTP.bloggerPublish(operation: route.operation, input: request.input, selector: request.selector,
                                         path: path, query: query)
        case .post where route.profile == "blogger", .patch where route.profile == "blogger":
            guard request.caller == "view", route.scopes == ["read", "write"],
                  try principal().method == "oauth", !trailingSlash,
                  path.count >= 5, request.selector == path[3], request.input["resource"] == .string(path[3])
            else { throw ComponentAdapterError.denied }
            if case .post = command {
                guard route.operation == "create", query == [.init(name: "isDraft", value: "true")] else {
                    throw ComponentAdapterError.denied
                }
            } else {
                guard route.operation == "edit", path.count == 6, request.input["id"] == .string(path[5]),
                      query == [.init(name: "publish", value: "false")] else { throw ComponentAdapterError.denied }
            }
        case .wordpressUpload:
            guard case .bound = route.endpoint, route.operation == "upload",
                  route.scopes.contains("media.upload"), request.caller == "view",
                  query.isEmpty, !trailingSlash else { throw ComponentAdapterError.denied }
        case .query, .graphqlMutation, .postBatch, .paperlessUpload:
            guard query.isEmpty else { throw ComponentAdapterError.denied }
        default: break
        }
        var url = try endpoint.url(segments: path, query: query, trailingSlash: trailingSlash)
        let plan = try command.prepare(on: endpoint, path: path, action: route.action, headers: headers,
                                       profile: route.profile)
        if route.profile == "xero" {
            guard try endpoint.url().absoluteString == "https://api.xero.com", !endpoint.privateNetwork,
                  !trailingSlash, try principal().method == "oauth" else { throw ComponentAdapterError.denied }
            try GroupHTTP.xeroRead(operation: route.operation, input: request.input, selector: request.selector,
                                   path: path, query: query, headers: plan.headers)
        }
        if route.profile == "googlehealth" {
            guard route.action == "read", request.caller == "view", !trailingSlash, headers.isEmpty else {
                throw ComponentAdapterError.denied
            }
            url = try GroupHTTP.healthURL(command, endpoint: endpoint, path: path, query: query, scopes: route.scopes)
        }
        if ReportRead.profiles.contains(route.profile) {
            guard query.isEmpty, !trailingSlash else { throw ComponentAdapterError.denied }
            if ReportRead.gaProfiles.contains(route.profile) {
                guard path.count == 3 else { throw ComponentAdapterError.denied }
                let property = String(path[2].dropLast(":runReport".count))
                try verifyReport(property: property)
                url = try endpoint.validate(url.absoluteString.replacingOccurrences(of: "%3ArunReport", with: ":runReport"))
            } else {
                try verifySearch()
            }
        }
        if route.profile == "miro", route.operation == "move", plan.mutating {
            throw ComponentAdapterError.denied
        }
        if route.profile == "immich", plan.mutating {
            guard query.isEmpty, !trailingSlash else { throw ComponentAdapterError.denied }
            try ImmichWrite.authorize(command, route: route, caller: request.caller, selector: request.selector, path: path)
        }
        return try await deliver(plan, url: url, limit: limit, destinationEndpoint: endpoint)
    }

    /// The only multi-row write. No caller-supplied URL, headers, body,
    /// retry flag or alternative profile can use this path.
    func miroPosition(_ patch: MiroPatch) async throws -> ServiceResponse {
        try requireSelectedPurposes()
        let endpoint = try endpoint()
        guard let miroSequence, route.profile == "miro", route.operation == "move", route.action == "update",
              route.scopes == ["read","write"], request.caller == "view",
              request.profile == "miro", request.action == "update", request.operation["id"] == .string("move"),
              request.selector == patch.resource, request.conditional == nil,
              try endpoint.url().absoluteString == MiroScope.origin,
              try principal().method == "oauth", try principal().entry == "miro"
        else { throw ComponentAdapterError.denied }
        let plan = try ServiceCommand.patch(patch.body).prepare(on: endpoint, path: patch.path,
            action: route.action, headers: [:], profile: "miro")
        try miroSequence.withLock { try $0.begin(patch, approved: request.input) }
        let response = try await deliver(plan, url: endpoint.url(segments: patch.path), limit: 128 << 10, miro: patch)
        if response.status == 200 {
            let receipt = try GroupS05.decode(response, wire: .move(patch))
            try miroSequence.withLock { try $0.acknowledge(patch, id: receipt["id"]) }
        }
        return response
    }

    func confirmMiroPosition(_ patch: MiroPatch, readback: CJ) throws {
        guard let miroSequence else { throw ComponentAdapterError.denied }
        try miroSequence.withLock { try $0.confirm(patch, readback: readback) }
    }

    private func deliver(_ plan: ServicePlan, url: URL, limit: Int,
                         destinationEndpoint: ServiceEndpoint? = nil, miro: MiroPatch? = nil) async throws -> ServiceResponse {
        guard (0...ServiceTransport.maximum).contains(limit),
              (plan.body?.count ?? 0) <= ServiceTransport.maximum else { throw ComponentAdapterError.limit }
        let endpoint = try destinationEndpoint ?? endpoint()
        if case .publicAPI = route.endpoint {
            if PublicCatalog.hosts[endpoint.authority] != nil {
                try requireSelectedPurposes()
            }
            var expected = try route.publicEndpoint(for: request.operation)
            if route.profile == "wikipedia" {
                guard let language = request.input["language"]?.stringValue else { throw ComponentAdapterError.denied }
                expected = try PublicCatalog.wikipedia(language, base: expected)
            }
            guard account == nil, try expected.url() == endpoint.url() else { throw ComponentAdapterError.denied }
            try PublicServiceAPI.check(plan, endpoint: endpoint, url: url, limit: limit)
            try await check()
            let result = try await transport.send(endpoint, url: url, method: plan.method, headers: plan.headers,
                                                  body: plan.body, limit: limit, timeout: 15, beforeWrite: { try await check() })
            try await check()
            return result
        }
        if ReportRead.profiles.contains(route.profile) {
            try requireSelectedPurposes()
            guard route.action == "read", !plan.mutating, limit <= 4 << 20 else { throw ComponentAdapterError.denied }
        }
        let account = try principal()
        var fields = plan.headers
        let secret = try await request.accountSecret(account, requiring: route.scopes)
        var destination = url
        try ServiceCredentials.apply(secret, account: account, endpoint: endpoint, url: &destination, headers: &fields, method: plan.method)
        let reviewed = HostCapability.isEcosystemProfile(route.profile)
        if reviewed {
            protectCredential(secret, authorization: fields["Authorization"])
            if account.declaration == "trello" {
                let credential = try GroupHTTP.trello(secret)
                protectCredential(credential.key, authorization: nil)
                protectCredential(credential.token, authorization: nil)
            }
            if ["nextcloud", "caldav", "carddav"].contains(account.declaration) {
                let credential = try NextcloudCredential.decode(secret, subject: account.subject)
                protectCredential(credential.password, authorization: fields["Authorization"])
            }
        }
        let recheck: @Sendable () async throws -> Void = {
            try await check()
            if route.profile == "miro" { try requireSelectedPurposes() }
            if reviewed {
                guard let host = request.host else { throw ComponentAdapterError.denied }
                let live = try HostAccountVault(host: host).read(account)
                if route.profile == "trakt" {
                    guard let client = live.oauth?.client, client == plan.headers["trakt-api-key"]
                    else { throw ComponentAdapterError.denied }
                }
                guard !live.expired, live.refreshPending != true, live.access == secret else {
                    throw ComponentAdapterError.denied
                }
            }
        }
        if route.profile == "trakt" { try await recheck() }
        else { try await check() }
        if plan.mutating {
            try mutation.withLock {
                guard $0 == .none || (miro != nil && $0 == .dispatched) else { throw ComponentAdapterError.denied }
                $0 = .dispatched
            }
        }
        do {
            var result = try await transport.send(endpoint, url: destination, method: plan.method,
                                                  headers: fields, body: plan.body, limit: limit,
                                                  beforeWrite: {
                try await recheck()
                if route.profile == "googledrive" { try GoogleDriveService.requireView(account) }
            })
            if plan.mutating {
                if miro == nil, [409, 412].contains(result.status) { mutation.withLock { $0 = .conflict } }
                if result.status >= 500 || result.status == 408 { throw ComponentAdapterError.unknown }
            }
            try await recheck()
            if route.profile == "toggl", account.declaration == "toggl", account.method == "token",
               route.scopes.contains("entries.read"), result.status == 200, destination.path == "/api/v9/me" {
                result = try TogglIdentity.project(result, method: plan.method,
                                                   destination: destination.absoluteString, subject: account.subject)
            }
            if reviewed {
                let protected = credentials.withLock { $0 }
                guard !protected.contains(where: { token in
                    result.body.range(of: Data(token.utf8)) != nil || result.headers.values.contains { $0.contains(token) }
                }) else { try rejectReflection() }
            }
            return result
        } catch {
            if plan.mutating {
                // An unconfirmed row seals its sequence. Keep .dispatched
                // so the adapter may return the partial, uncertain receipt.
                if miro == nil { mutation.withLock { $0 = .unknown } }
                throw ComponentAdapterError.unknown
            }
            throw error
        }
    }
}

extension ServiceResponse {
    /// Multi-status and provider-level per-object errors require separate
    /// verification. A 202 is only an acknowledgement, not delivery.
    func requireSuccess() throws {
        switch status {
        case 207: throw ComponentAdapterError.invalid
        case 200..<300: break
        case 401, 403: throw ComponentAdapterError.denied
        case 409, 412: throw ComponentAdapterError.conflict
        case 429, 503: throw ComponentAdapterError.unavailable
        default: throw ComponentAdapterError.failed
        }
    }
}

extension ServiceSession {
    /// Never reconstruct opaque next links. In addition to the endpoint's
    /// same-path check, require the service to validate the new query scope.
    func next(_ link: String, pages: inout ServicePagination, headers: [String: String] = [:],
              validate: ([URLQueryItem]) -> Bool) async throws -> ServiceResponse {
        guard !["googlehealth", "xero"].contains(route.profile), !ReportRead.profiles.contains(route.profile) else { throw ComponentAdapterError.denied }
        let endpoint = try endpoint()
        let url = try pages.next(link, on: endpoint)
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              !items.isEmpty, Set(items.map(\.name)).count == items.count, validate(items)
        else { throw ServiceTransportError.pagination }
        let plan = try ServiceCommand.get.prepare(on: endpoint, path: [], action: route.action, headers: headers)
        return try await deliver(plan, url: url, limit: 2_097_152)
    }
}

extension ServiceResponse {
    func chunk(range: Range<Int>, total: Int) throws -> Data {
        guard status == 206, !range.isEmpty, range.lowerBound >= 0, range.upperBound <= total,
              body.count == range.count,
              headers["content-range"] == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
        else { throw ComponentAdapterError.invalid }
        return body
    }
}

extension ServiceSession {
    /// Stream one pin-checked representation into a disposable sink. Publish
    /// the staged result only after every chunk (and the final lease) passes.
    func stream(path: [String], query: [URLQueryItem] = [], etag: String, total: Int, limit: Int,
                consume: @Sendable (Data) async throws -> Void) async throws {
        guard total > 0, total <= limit, total <= ServiceTransport.maximum else {
            throw ComponentAdapterError.limit
        }
        for offset in stride(from: 0, to: total, by: 1 << 20) {
            let range = offset..<min(offset + (1 << 20), total)
            let response = try await send(.get, path: path, query: query, headers: [
                "Range": "bytes=\(offset)-\(range.upperBound - 1)", "If-Match": etag
            ], limit: range.count)
            try response.requireSuccess()
            guard response.headers["etag"] == etag else { throw ComponentAdapterError.conflict }
            let data = try response.chunk(range: range, total: total)
            try await check()
            try await consume(data)
        }
        try await check()
    }
}

extension ServiceSession {
    /// A specialized protocol may need several frames for a single approved
    /// change. Reserve once just before the first frame with possible effects.
    /// Success stays dispatched so a failed read-back cannot look like refusal.
    func beginSpecializedMutation() async throws {
        guard case .specialized = route.endpoint else { throw ComponentAdapterError.denied }
        try await reserveMutation()
    }

    func beginRemoteMCPMutation() async throws {
        switch route.endpoint {
        case .official, .bound: break
        default: throw ComponentAdapterError.denied
        }
        guard try principal().method == "oauth", route.methods == ["oauth"] else { throw ComponentAdapterError.denied }
        try await reserveMutation()
    }

    private func reserveMutation() async throws {
        guard ["create", "update", "send", "delete"].contains(route.action)
        else { throw ComponentAdapterError.denied }
        try await check()
        try mutation.withLock {
            guard $0 == .none else { throw ComponentAdapterError.denied }
            $0 = .dispatched
        }
    }

    /// Only for conclusive refusal of the entire change, never partial success.
    func rejectSpecializedMutation() {
        mutation.withLock { if $0 == .dispatched { $0 = .conflict } }
    }

    func uncertainSpecializedMutation() {
        mutation.withLock { if $0 == .dispatched { $0 = .unknown } }
    }
}

extension ServiceSession {
    /// Graph draft submission is an empty POST, not a general bodyless RPC.
    func submitOutlookDraft(_ id: String) async throws -> ServiceResponse {
        guard route.profile == "outlook", route.operation == "send", route.action == "send",
              route.origin == OutlookOAuth.origin, request.caller == "view",
              route.scopes.isSuperset(of:["mail.send","mail.draft"]),
              try endpoint().url().absoluteString == OutlookOAuth.origin + "/v1.0",
              id.wholeMatch(of:/[A-Za-z0-9_+=-]{1,512}/) != nil else { throw ComponentAdapterError.denied }
        let url = try endpoint().url(segments:["me","messages",id,"send"])
        var headers = OutlookOAuth.prefer
        headers["content-type"] = "application/json"
        let plan = ServicePlan(method:"POST",headers:headers,body:Data(),mutating:true)
        return try await deliver(plan,url:url,limit:65536)
    }
}

extension ServiceSession {
    /// Gmail trash/untrash require an empty POST. No arbitrary verb or path.
    func gmailTrash(_ id: String, restore: Bool) async throws -> ServiceResponse {
        guard route.profile == "gmail", route.operation == (restore ? "change" : "trash"),
              route.action == "update", route.scopes.contains(restore ? "mail.organize" : "mail.trash"),
              request.caller == "view", route.origin == GmailOAuth.origin,
              try endpoint().url().absoluteString == GmailOAuth.origin + "/gmail/v1/users/me",
              id.wholeMatch(of:/[A-Za-z0-9_-]{1,512}/) != nil else { throw ComponentAdapterError.denied }
        let url = try endpoint().url(segments:["messages",id,restore ? "untrash" : "trash"])
        return try await deliver(ServicePlan(method:"POST",headers:[:],body:Data(),mutating:true),url:url,limit:128 << 10)
    }
}

extension ServiceSession {
    /// Preserve Graph's literal colon path delimiters while percent-encoding
    /// the item ID and file name. There is no general raw URL dispatch.
    func beginOneDriveUpload(drive: String, parent: String, name: String) async throws -> ServiceResponse {
        let target = try endpoint()
        guard route.profile == "onedrive", route.operation == "upload", route.action == "create",
              route.scopes.isSuperset(of:["drive.read","drive.upload","drive.write"]), request.caller == "view",
              try target.url().absoluteString == OutlookOAuth.origin + "/v1.0",
              OneDrive.validID(drive), OneDrive.validID(parent), try OneDrive.leaf(name) == name else {
            throw ComponentAdapterError.denied
        }
        let path = ["drives",drive,"items",parent + ":",name + ":","createUploadSession"]
        let encoded = try target.url(segments:path).absoluteString
        let url = try target.validate(encoded.replacingOccurrences(of:"%3A/",with:":/"))
        let item = CJ.object(["name":.string(name),"@microsoft.graph.conflictBehavior":.string("fail")])
        let command = ServiceCommand.post(.object(["item":item]))
        let plan = try command.prepare(on:target,path:path,action:route.action,headers:[:])
        return try await deliver(plan,url:url,limit:32 << 10)
    }
}

extension ServiceSession {
    /// The complete path is pinned by the signed profile. No caller headers,
    /// query, pagination, body, redirect or credential fallback is available.
    func readStandardService(_ provider: OAuthProvider) async throws -> CJ {
        let account = try principal()
        let target = try endpoint()
        let url = try target.url()
        guard let host = request.host, let profile = provider.standard,
              route.profile == profile.profileID, route.operation == profile.read.operation,
              route.scopes == [profile.read.scope], url.absoluteString == profile.origin + profile.read.path
        else { throw ComponentAdapterError.denied }

        let access = try await request.accountSecret(account, requiring: route.scopes)
        let vault = HostAccountVault(host: host)
        let secret = try vault.read(account)
        guard secret.access == access, !secret.expired, secret.refreshPending != true,
              provider.accepts(secret, for: account) else { throw ComponentAdapterError.denied }
        let recheck: @Sendable () async throws -> Void = {
            try await check()
            let current = await request.store.snapshot()
            try current.requirePairedDevice(request.device)
            let active = try OAuthServiceRead.provider(for: account, binding: request.binding,
                                                       operation: request.operation, in: current)
            guard active.sameAuthorization(as: provider), !secret.expired,
                  try vault.read(account).version == secret.version else { throw ComponentAdapterError.denied }
        }
        try await recheck()
        let response: ServiceResponse
        do {
            response = try await transport.send(target, url: url, method: "GET",
                headers: ["Accept": "application/json", "Authorization": "Bearer " + access],
                limit: OAuthReadProjection.maximumResponse, timeout: 15, beforeWrite: recheck)
        } catch ServiceTransportError.limit {
            throw ComponentAdapterError.limit
        } catch ServiceTransportError.connection, ServiceTransportError.timeout {
            throw ComponentAdapterError.unavailable
        }
        try await recheck()
        let output = try OAuthReadProjection.decode(response, fields: profile.read.fields, secret: secret)
        try await recheck()
        return output
    }
}

extension ServiceSession {
    /// One multipart create. Never use update, a caller-supplied URL, a
    /// provider redirect or a generic multipart API.
    func createDriveFile(parent: String, name: String, data: Data) async throws -> ServiceResponse {
        let target = try endpoint()
        guard route.profile == "googledrive", route.operation == "upload", route.action == "create",
              route.scopes == ["drive.list","drive.write"], request.caller == "view",
              try target.url().absoluteString == GoogleDriveOAuth.origin,
              GoogleDriveItem.valid(parent), try GoogleDriveItem.leaf(name) == name,
              data.count <= GoogleDriveCatalog.uploadLimit else { throw ComponentAdapterError.denied }
        let url = try target.url(segments:["upload","drive","v3","files"],
            query:GoogleDriveCatalog.metadata + [.init(name:"uploadType",value:"multipart")])
        return try await deliver(GoogleDriveUpload.multipart(parent:parent,name:name,data:data),url:url,limit:65_536)
    }
}

extension ServiceSession {
    /// Drive is a second authority only for these closed, single-file GETs.
    /// deliver() retains the original account, grant, transport and token checks.
    @discardableResult
    func workspaceFile(id: String, editing: Bool) async throws -> String {
        let office = try WorkspaceOffice(self,id:id)
        let downloading = route.operation == "export"
        if downloading {
            try WorkspaceOffice.requireExport(self)
            try await WorkspaceOffice.approved(request)
        }
        let (target,url) = try office.drive(id:id,exporting:false)
        let plan = ServicePlan(method:"GET",headers:["Accept":"application/json"],body:nil,mutating:false)
        let response = try await deliver(plan,url:url,limit:32 << 10,destinationEndpoint:target)
        return try office.version(response,id:id,editing:editing,downloading:downloading)
    }

    func workspaceBatchUpdate(id: String, body: CJ) async throws -> ServiceResponse {
        let office = try WorkspaceOffice(self,id:id)
        guard route.action == "update", request.conditional == nil, body["requests"]?.arrayValue?.isEmpty == false
        else { throw ComponentAdapterError.denied }
        try await WorkspaceOffice.approved(request)
        let target = try endpoint()
        let url = try office.batch(id:id,target:target)
        let plan = try ServiceCommand.post(body).prepare(on:target,path:[],action:route.action,headers:[:])
        return try await deliver(plan,url:url,limit:2 << 20)
    }

    func workspaceExport(id: String) async throws -> CJ {
        let office = try WorkspaceOffice(self,id:id)
        try WorkspaceOffice.requireExport(self)
        try await WorkspaceOffice.approved(request)
        _ = try await office.destination(self)
        let before = try await workspaceFile(id:id,editing:false)
        let (target,url) = try office.drive(id:id,exporting:true)
        let plan = ServicePlan(method:"GET",headers:["Accept":office.mime],body:nil,mutating:false)
        let response = try await deliver(plan,url:url,limit:WorkspaceOffice.limit,destinationEndpoint:target)
        try office.validate(response)
        guard try await workspaceFile(id:id,editing:false) == before else { throw ComponentAdapterError.conflict }
        return try await office.save(response.body,session:self)
    }
}

extension ServiceSession {
    private func verifyReport(property: String?) throws {
        guard ReportRead.gaProfiles.contains(route.profile), route.origin == ReportRead.analytics,
              route.scopes == ["read"], try principal().method == "oauth",
              try endpoint().url().absoluteString == ReportRead.analytics else { throw ComponentAdapterError.denied }
        if let property {
            guard let selected = request.selector, selected.wholeMatch(of: #/[1-9][0-9]{0,18}/[1-9][0-9]{0,18}/#) != nil,
                  selected.hasSuffix("/" + property) else { throw ComponentAdapterError.denied }
        }
    }

    func analyticsAccounts(query: [URLQueryItem]) async throws -> ServiceResponse {
        try await analyticsAdmin(property: nil, query: query)
    }

    func analyticsStreams(propertyID: String, query: [URLQueryItem]) async throws -> ServiceResponse {
        try await analyticsAdmin(property: propertyID, query: query)
    }

    private func analyticsAdmin(property: String?, query: [URLQueryItem]) async throws -> ServiceResponse {
        try verifyReport(property: property)
        let target = try ServiceEndpoint(official: ReportRead.admin)
        let url = try ReportRead.accountURL(target, property: property, query: query)
        let plan = ServicePlan(method: "GET", headers: ["accept": "application/json"], body: nil, mutating: false)
        return try await deliver(plan, url: url, limit: 2 << 20, destinationEndpoint: target)
    }

    private func verifySearch() throws {
        guard ReportRead.searchProfiles.contains(route.profile), route.origin == ReportRead.console,
              route.scopes == ["read"], try principal().method == "oauth",
              try endpoint().url().absoluteString == ReportRead.console else { throw ComponentAdapterError.denied }
    }

    func searchAnalytics(site: String, body: CJ) async throws -> ServiceResponse {
        try verifySearch()
        guard request.selector == site else { throw ComponentAdapterError.denied }
        let (target, url) = try ServiceEndpoint.searchConsole(site: site)
        return try await deliver(ReportRead.post(body, analytics: false), url: url, limit: 2 << 20,
                                 destinationEndpoint: target)
    }
}
