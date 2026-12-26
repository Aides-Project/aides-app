import AidesCore
import Foundation
import UniformTypeIdentifiers

extension WebDAVClient {
    private static let limit = 32 << 20

    /// Resolve exactly the same view/installation/Area/device/file scope.
    /// This is an internal H1 read, never a new credential or file grant.
    private func fileRequest() throws -> HostRequest {
        let r = session.request
        guard r.caller == "view", r.selector != nil, (nextcloud != nil || r.selector == "dav"), r.capability == "service",
              ["upload", "replace", "download"].contains(session.route.operation),
              session.route.scopes.contains("dav.read") else { throw ComponentAdapterError.denied }
        return HostRequest(input:.object([:]), operation:r.operation, execution:r.execution, settings:r.settings,
            action:"read", capability:"file", caller:r.caller, profile:nil, binding:r.binding, device:r.device,
            id:r.id, target:r.target, directory:nil, host:r.host, store:r.store, selector:r.selector,
            localModel:nil, conditional:nil, check:{ try await session.check() },
            credential:{ throw ComponentAdapterError.denied })
    }

    private func read(_ item: WebDAVEntry, maximum: Int = Self.limit) async throws -> Data {
        guard item.kind == "file", !item.partial else { throw ComponentAdapterError.invalid }
        let limit = min(Self.limit,maximum)
        guard item.size <= limit else { throw ComponentAdapterError.limit }
        let headers = item.etag.isEmpty ? [:] : ["If-Match":item.etag]
        let response = try await session.send(.get, path:remote(item.path), headers:headers, limit:limit)
        guard response.status == 200 else { throw try WebDAVFailure(response) }
        guard response.headers["content-range"] == nil,
              item.etag.isEmpty || response.headers["etag"] == item.etag,
              item.size < 0 || response.body.count == item.size else { throw ComponentAdapterError.conflict }
        return response.body
    }

    /// A current, strong tag and an exact length are mandatory whenever
    /// the user selected a specific row for a preview or a cross-source copy.
    func pinnedBytes(_ item: WebDAVEntry, maximum: Int) async throws -> Data {
        guard item.path == path, WebDAVEntry.strong(item.etag), item.size >= 0 else {
            throw ComponentAdapterError.conflict
        }
        let data = try await read(item,maximum:maximum)
        let checked = try await find(path,depth:0).selfItem
        guard !checked.partial, checked.kind == "file", checked.size == data.count,
              checked.etag == item.etag else { throw ComponentAdapterError.conflict }
        return data
    }

    private func requireApprovedRead() async throws {
        let request = session.request
        let receipt = await request.store.snapshot().components.receipts[request.id]
        guard request.caller == "view", request.localModel == nil,
              receipt?["status"] == .string("dispatching"), receipt?["device"]?.uuid == request.device,
              receipt?["binding"]?.uuid == request.binding.id, receipt?["operation"] == .string(session.route.operation)
        else { throw ComponentAdapterError.denied }
        try ComponentFilePin.validate(path.name)
    }

    /// A native preview is projected in memory. No staging, file token,
    /// document URL or credential is passed to the requesting page.
    func preview() async throws -> CJ {
        try await requireApprovedRead()
        guard let page = (input["page"] ?? .int(1)).intValue, (1...500).contains(page),
              session.request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
        else { throw ComponentAdapterError.invalid }
        let item = try await existing(path)
        let projection = try await FilePreviewHost.project(name:path.name,page:page,token:"inline",
                                                           check:{ try await session.check() }) { limit in
            try await pinnedBytes(item,maximum:limit)
        }
        let type = UTType(filenameExtension:(path.name as NSString).pathExtension)?.preferredMIMEType
        return .object(["name":.string(path.name),"kind":.string("staged"),"size":.int(item.size),
                        "mediaType":.string(type ?? "application/octet-stream"),"preview":projection])
    }

    func download() async throws -> CJ {
        let request = try fileRequest()
        try await requireApprovedRead()
        guard let expected = (input["etag"] ?? .string("")).stringValue else { throw ComponentAdapterError.invalid }
        let item = try await find(path, depth:0).selfItem
        guard expected.isEmpty || expected == item.etag else { throw ComponentAdapterError.conflict }
        let data: Data
        if nextcloud != nil, !expected.isEmpty { data = try await pinnedBytes(item, maximum: Self.limit) }
        else { data = try await read(item) }
        var file = try HostFile.stage(data, name:path.name)
        if nextcloud != nil {
            file.nextcloudDownload = try NextcloudDownload(session.request, in: await request.store.snapshot())
        }
        guard case .staged(_,let digest) = file.source else { throw ComponentAdapterError.failed }
        let scope = try await HostFiles.scope(request)
        let token = try await HostFileVault.shared.issue(file,scope:scope)
        do {
            try await session.check()
            var fields = result("ok",rows:[item.row])
            fields["file"] = file.metadata(token,digest:digest)
            return .object(fields)
        } catch {
            await HostFileVault.shared.revoke(token)
            throw error
        }
    }

    func expectedTag() throws -> String {
        guard let tag = input["etag"]?.stringValue, WebDAVEntry.strong(tag) else {
            throw ComponentAdapterError.conflict
        }
        return tag
    }

    func vacant(_ target: WebDAVPath) async throws {
        try await checkParents(of:target)
        let response = try await session.send(.propfind(depth:0),path:remote(target))
        if response.status == 404 { return }
        if response.status == 207 || response.status == 200 { throw ComponentAdapterError.conflict }
        throw try WebDAVFailure(response)
    }

    func existing(_ target: WebDAVPath) async throws -> WebDAVEntry {
        let tag = try expectedTag()
        let item: WebDAVEntry
        do { item = try await find(target,depth:0).selfItem }
        catch let missing as WebDAVFailure where missing.code == 404 {
            // The selected version disappeared before dispatch. An identical
            // error on read-back after COPY is still an unknown outcome.
            throw ComponentAdapterError.conflict
        }
        guard item.kind == "file", !item.partial, item.etag == tag else { throw ComponentAdapterError.conflict }
        return item
    }

    private func selected() async throws -> (name:String,data:Data) {
        let request = try fileRequest()
        let token = try input.field("handle")
        let scope = try await HostFiles.scope(request)
        let item = try await HostFileVault.shared.resolve(token,scope:scope,action:"read")
        let data = try await HostFiles.read(request,handle:token,limit:Self.limit)
        return (item.name,data)
    }

    func uploadReview() async throws -> String {
        let tag = try session.route.operation == "replace" ? expectedTag() : "*"
        let (name,bytes) = try await selected()
        let condition = session.route.operation == "replace" ? "If-Match " + tag : "If-None-Match *"
        return "\(name.debugDescription) (\(bytes.count) B, SHA-256 \(ComponentAdapterHost.digest(bytes))) → \(path.text.debugDescription) · \(condition)"
    }

    func upload() async throws -> CJ {
        let replacing = session.route.operation == "replace"
        var headers = ["Content-Type":"application/octet-stream"]
        if replacing {
            let current = try await existing(path)
            if let nextcloud {
                _ = try await nextcloud.selected(path, etag: current.etag, forUpdate: true)
            }
            // A server may advertise entity tags while ignoring HTTP
            // preconditions. Probe without changing the file and fail closed
            // if this endpoint accepts the impossible version or lacks HEAD.
            let mismatch = "\"aides-\(UUID().uuidString)\""
            let probe = try await session.send(.head,path:remote(path),headers:["If-Match":mismatch],limit:0)
            guard probe.status == 412 else { throw ComponentAdapterError.conflict }
            headers["If-Match"] = current.etag
        } else {
            try await nextcloud?.requireParent(path)
            try await vacant(path)
        }
        let (_,bytes) = try await selected()
        let digest = ComponentAdapterHost.digest(bytes)
        let response = try await session.send(.put(bytes),path:remote(path),headers:headers,limit:65536)
        try response.requireSuccess()
        guard replacing ? [200,204].contains(response.status) : response.status == 201 else {
            throw ComponentAdapterError.unknown
        }
        let item = try await find(path,depth:0).selfItem
        let returned = try await read(item)
        guard ComponentAdapterHost.digest(returned) == digest else { throw ComponentAdapterError.unknown }
        var fields = result("verified",rows:[item.row])
        fields["digest"] = .string(digest)
        return .object(fields)
    }
}
