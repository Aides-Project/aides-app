import AidesCore
import Foundation
import UniformTypeIdentifiers

extension DropboxDrive {
    /// Derive an H1 invocation from the active approved transfer. The host
    /// file handle remains bound to installation, Area, resource and device.
    func local(_ args: CJ = .object([:])) throws -> HostRequest {
        let r = session.request
        guard r.caller == "view", ["upload","replace","download"].contains(operation),
              r.action == (operation == "replace" ? "update" : "create"),
              r.input["resource"] == .string(resource) else { throw ComponentAdapterError.denied }
        try EcoN09.requirePurposes(r.purposeGrant, for: operation)
        return HostRequest(input:args,operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:r.caller,profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:r.selector,
            localModel:nil,conditional:nil,check: {
                try await session.check()
                try EcoN09.requirePurposes(r.purposeGrant, for: operation)
            }, credential:{ throw ComponentAdapterError.denied }, purposeGrant:r.purposeGrant)
    }

    func sourceFile() async throws -> HostFile {
        let request = try local(), scope = try await HostFiles.scope(request)
        let file = try await HostFileVault.shared.resolve(input.field("handle"),scope:scope,action:"read")
        guard case .external(let pin) = file.source, pin.name != nil,
              let grant = try HostFileSelection.grants(request.settings)["source"],
              grant.actions.contains("read"), grant.resource == resource, grant.binding == request.binding.id,
              grant.target == request.target, grant.pin.root == pin.root, grant.pin.name == nil || grant.pin == pin,
              try DropboxItem.leaf(input.field("name")).utf8.elementsEqual(file.name.utf8),
              try input.field("digest").wholeMatch(of:/[0-9a-f]{64}/) != nil else { throw ComponentAdapterError.denied }
        guard file.size <= DropboxAPI.byteLimit else { throw ComponentAdapterError.limit }
        try await HostFiles.check(request,file:file)
        return file
    }

    func destination() async throws -> ComponentFilePin {
        guard operation == "download" else { throw ComponentAdapterError.denied }
        try await session.check()
        let request = try local(), scope = try await HostFiles.scope(request)
        let directory = try input.field("directory"), name = try DropboxItem.leaf(input.field("name"))
        try ComponentFilePin.validate(name)
        let file = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard case .external(let pin) = file.source, pin.name == nil,
              let grant = try HostFileSelection.grants(request.settings)["output"], grant.pin == pin,
              grant.resource == resource, grant.actions == ["create"], grant.binding == request.binding.id,
              grant.target == request.target else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(request,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin
    }

    func save(_ bytes: Data, name: String) async throws -> CJ {
        _ = try await destination()
        let scope = try await HostFiles.scope(local())
        let handle = try await HostFileVault.shared.issue(HostFile.stage(bytes,name:name),scope:scope)
        do {
            let args = try CJ.object(["directory":.string(input.field("directory")),
                                       "name":.string(name),"handle":.string(handle)])
            let saved = try await FileSaveHost.execute(local(args))
            await HostFileVault.shared.revoke(handle)
            return saved
        } catch {
            await HostFileVault.shared.revoke(handle)
            throw error
        }
    }

    func download() async throws -> CJ {
        let request = session.request
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        let parent = try await api.resolve(folder)
        let item = try await api.select(input,parent:parent)
        if operation == "download" {
            guard try input.field("name").utf8.elementsEqual(item.name.utf8) else { throw ComponentAdapterError.conflict }
            _ = try await destination()
        } else {
            let receipt = await request.store.snapshot().components.receipts[request.id]
            guard receipt?["status"] == .string("dispatching"), receipt?["binding"] == .id(request.binding.id),
                  receipt?["operation"] == .string("preview"), receipt?["device"] == .id(request.device),
                  request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object"),
                  let limit = FilePreviewSupport.maximumBytes(for:item.name), item.size <= limit
            else { throw ComponentAdapterError.denied }
        }
        let bytes = try await api.bytes(item)
        try await api.confirm(item,parent:parent,path:folder,name:item.name)
        if operation == "download" { return try await save(bytes,name:item.name) }
        guard let page = (input["page"] ?? .int(1)).intValue, page > 0 else { throw ComponentAdapterError.invalid }
        let preview = try await FilePreviewHost.project(name:item.name,page:page,token:"inline",
                                                       check:{ try await session.check() }) { limit in
            guard bytes.count <= limit else { throw ComponentAdapterError.limit }
            return bytes
        }
        let type = UTType(filenameExtension:(item.name as NSString).pathExtension)?.preferredMIMEType
        return .object(["name":.string(item.name),"kind":.string("staged"),"size":.int(bytes.count),
                        "mediaType":.string(type ?? "application/octet-stream"),"preview":preview])
    }

    func upload() async throws -> CJ {
        let file = try await sourceFile()
        let data = try await HostFiles.read(local(),handle:input.field("handle"),limit:DropboxAPI.byteLimit)
        let digest = ComponentAdapterHost.digest(data)
        guard data.count == file.size, input["digest"] == .string(digest) else { throw ComponentAdapterError.conflict }
        let parent = try await api.resolve(folder)
        guard input["folderVersion"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
        let old = operation == "replace" ? try await api.select(input,parent:parent) : nil
        _ = try await sourceFile()
        let item = try await api.upload(data,name:file.name,parent:parent,path:folder,replacing:old)
        return result([item.row(folder)],version:item.version,status:"verified",digest:digest)
    }
}

extension EcoN09 {
    /// Local-only review. No rev, directory contents or bytes are fetched
    /// from Dropbox until the gateway has approved these exact inputs.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let drive = try DropboxDrive(await route.authorize(request,transport:.init()))
        let account = try drive.session.principal()
        let path = drive.resource + (drive.folder.isEmpty ? "" : "/" + drive.folder)
        let heading = "Dropbox · \(account.name.debugDescription) · \(path.debugDescription)\n"
        let input = request.input
        switch route.operation {
        case "upload","replace":
            let file = try await drive.sourceFile()
            let mode = route.operation == "upload" ? "Create copy / 新副本" : "Replace revision / 替换指定版本"
            let version = try input.field("folderVersion")
            let specific = route.operation == "replace" ? try input.field("id") + " · " + input.field("version") : ""
            return try heading + mode + " · " + specific.debugDescription + "\n" +
                file.name.debugDescription + " (\(file.size) B) · SHA-256 " + input.field("digest") + "\n" + version.debugDescription
        case "download":
            let output = try await drive.destination()
            return try heading + input.field("id").debugDescription + " · " + input.field("version").debugDescription +
                " → " + output.root.lastPathComponent.debugDescription + "/" + input.field("name").debugDescription
        case "mkdir":
            return try heading + "+ " + DropboxItem.leaf(input.field("name")).debugDescription +
                " · " + input.field("folderVersion").debugDescription
        case "move","rename":
            let target = route.operation == "move" ? (input["destination"]?.stringValue ?? "") : try input.field("name")
            let destination = route.operation == "move" ? drive.resource + "/" + target : target
            let destinationVersion = input["destinationVersion"]?.stringValue ?? ""
            return try heading + input.field("old").debugDescription + " → " + destination.debugDescription + "\n" +
                input.field("id").debugDescription + " · " + input.field("version").debugDescription +
                " · " + destinationVersion.debugDescription + "\nNo atomic revision check / 移动与改名不支持原子版本条件"
        default: throw ComponentAdapterError.denied
        }
    }
}
