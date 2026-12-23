import AidesCore
import Foundation
import UniformTypeIdentifiers

extension OneDrive {
    static let byteLimit = 32 << 20

    /// Bind H1 to the same device, folder resource and invocation. Never
    /// expose a Graph credential or permit a caller to synthesize a file path.
    func file(_ input: CJ = .object([:])) throws -> HostRequest {
        let r = session.request
        guard r.caller == "view", r.action == "create", ["download","upload"].contains(operation),
              r.localModel == nil, r.mailBasis == nil, r.conditional == nil,
              r.input["resource"] == .string(resource) else { throw ComponentAdapterError.denied }
        return HostRequest(input:input,operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:r.caller,profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:r.selector,
            localModel:nil,conditional:nil,check:{
                try await session.check()
                guard try !session.principal().expired else { throw ComponentAdapterError.denied }
            },credential:{ throw ComponentAdapterError.denied })
    }

    func output() async throws -> URL {
        let local = try file(), directory = try input.field("directory"), name = try Self.leaf(input.field("name"))
        let scope = try await HostFiles.scope(local)
        let target = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard case .external(let pin) = target.source, pin.name == nil,
              let grant = try HostFileSelection.grants(local.settings)["output"],
              grant.pin == pin, grant.resource == resource, grant.actions == ["create"]
        else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(local,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin.root.appending(path:name)
    }

    /// Review is local. No directory lookup, signed URL or transfer before
    /// approval. The gateway pins the complete original arguments and grant.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = OneDriveService.routes.first(where:{ request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        let drive = try OneDrive(await route.authorize(request,transport:.init()))
        if route.action == "read" { return nil }
        let target = drive.resource + (drive.folder.isEmpty ? "" : "/" + drive.folder)
        let args = drive.input
        let policy = "OneDrive · keep existing items"
        if drive.operation == "upload" {
            let source = try await drive.source()
            let digest = try args.field("digest")
            let version = try args.field("folderVersion")
            let local = source.name.debugDescription + " (\(source.size) B, SHA-256 " + digest + ")"
            return policy + "\n" + local + " → " + target.debugDescription + " · " + version.debugDescription
        }
        if drive.operation == "download" {
            let local = try await drive.output()
            return try policy + "\n" + target.debugDescription + "/" + args.field("id").debugDescription +
                " · " + args.field("version").debugDescription + " → " + local.path.debugDescription
        }
        return nil
    }

    func save(_ data: Data, name: String) async throws -> CJ {
        _ = try await output()
        let scope = try await HostFiles.scope(file())
        let staged = try HostFile.stage(data,name:name)
        let handle = try await HostFileVault.shared.issue(staged,scope:scope)
        do {
            let args = try CJ.object(["directory":.string(input.field("directory")),
                                      "name":.string(name),"handle":.string(handle)])
            let result = try await FileSaveHost.execute(file(args))
            await HostFileVault.shared.revoke(handle)
            return result
        } catch {
            await HostFileVault.shared.revoke(handle)
            throw error
        }
    }

    /// SharePoint is multi-tenant. Pin business transfers to the tenant
    /// authority reported for the authorized folder, never a suffix alone.
    static func tenant(_ webURL: String?) throws -> String? {
        guard let webURL, let parts = URLComponents(string:webURL),
              let host = parts.host?.lowercased(), host.hasSuffix(".sharepoint.com") else { return nil }
        guard parts.scheme == "https", parts.user == nil, parts.password == nil,
              parts.port == nil, host.split(separator:".").count == 3 else { throw ComponentAdapterError.denied }
        return try ServiceEndpoint(official:"https://" + host).host
    }

    /// A signed URL may originate only in a scoped Graph response, never an
    /// input. H6 also verifies TLS, public DNS, exact port/path and no redirects.
    static func ticketHost(_ ticket: String, upload: Bool, tenant: String?) throws -> String {
        guard let parts = URLComponents(string:ticket,encodingInvalidCharacters:false),
              let host = parts.host?.lowercased(), parts.port == nil, parts.scheme == "https",
              !parts.path.isEmpty, parts.path != "/", parts.user == nil, parts.password == nil,
              parts.fragment == nil else { throw ComponentAdapterError.denied }
        let personal = upload ? host.hasSuffix(".up.1drv.com") : host.hasSuffix(".files.1drv.com")
        let work = host.hasSuffix(".sharepoint.com") && host == tenant
        guard personal && tenant == nil || work else { throw ComponentAdapterError.denied }
        _ = try ServiceEndpoint(official:"https://" + host).validate(ticket)
        return host
    }

    /// The download ticket is never returned to the caller, persisted in a
    /// checkpoint or sent with a bearer token. Re-read the pinned version on
    /// either side of the transfer, including after an expired ticket.
    func bytes(_ entry: Item) async throws -> Data {
        guard !entry.directory, entry.size <= Self.byteLimit else { throw ComponentAdapterError.limit }
        for attempt in 0...1 {
            let query = [URLQueryItem(name:"$select",value:Self.fields + ",@microsoft.graph.downloadUrl")]
            let raw = try checked(await session.send(.get,path:path + [entry.id],query:query))
            guard try parse(raw,parent:entry.parent).version == entry.version else { throw ComponentAdapterError.conflict }
            let ticket = try raw.field("@microsoft.graph.downloadUrl")
            let host = try Self.ticketHost(ticket,upload:false,tenant:entry.tenantHost)
            try await session.check()
            let reply = try await session.transport.ticket(ticket,hosts:[host],limit:max(16384,entry.size),
                                                           beforeWrite:session.check)
            try await session.check()
            if [401,403,410].contains(reply.status), attempt == 0 { continue }
            guard reply.status == 200, reply.body.count == entry.size,
                  try await item(entry.id,parent:entry.parent).version == entry.version
            else { throw ComponentAdapterError.conflict }
            return reply.body
        }
        throw ComponentAdapterError.unavailable
    }

    func download() async throws -> CJ {
        if operation == "preview" {
            let request = session.request
            let receipt = await request.store.snapshot().components.receipts[request.id]
            guard receipt?["status"] == .string("dispatching"), receipt?["binding"] == .id(request.binding.id),
                  receipt?["operation"] == .string("preview"), receipt?["device"] == .id(request.device)
            else { throw ComponentAdapterError.denied }
        }
        let row = try await selected()
        guard !row.directory else { throw ComponentAdapterError.denied }
        if operation == "preview" {
            // Reject unsupported metadata before requesting any signed download URL.
            guard let limit = FilePreviewSupport.maximumBytes(for:row.name) else { throw ComponentAdapterError.unavailable }
            guard row.size <= limit else { throw ComponentAdapterError.limit }
        }
        if operation == "download" {
            guard try input.field("name").utf8.elementsEqual(row.name.utf8) else { throw ComponentAdapterError.conflict }
            _ = try await output()
        }
        let data = try await bytes(row)
        _ = try await selected()
        if operation == "download" { return try await save(data,name:row.name) }
        guard operation == "preview", let page = (input["page"] ?? .int(1)).intValue, page > 0,
              session.request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
        else { throw ComponentAdapterError.invalid }
        let preview = try await FilePreviewHost.project(name:row.name,page:page,token:"inline",
                                                        check:{ try await session.check() }) { limit in
            guard data.count <= limit else { throw ComponentAdapterError.limit }
            return data
        }
        let type = UTType(filenameExtension:(row.name as NSString).pathExtension)?.preferredMIMEType
        return .object(["name":.string(row.name),"kind":.string("staged"),"size":.int(row.size),
                        "mediaType":.string(type ?? "application/octet-stream"),"preview":preview])
    }
}
