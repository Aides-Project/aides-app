import AidesCore
import Foundation

extension GoogleDrive {
    /// Derive only a device- and invocation-scoped H1 request. No OAuth
    /// credential, caller path or arbitrary file action crosses this boundary.
    func local(_ args: CJ = .object([:])) throws -> HostRequest {
        let r = session.request
        guard ["upload","download","export"].contains(operation), r.action == "create",
              r.input["resource"] == .string(root) else { throw ComponentAdapterError.denied }
        return HostRequest(input:args,operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:"view",profile:nil,binding:r.binding,device:r.device,id:r.id,
            target:r.target,directory:nil,host:r.host,store:r.store,selector:root,localModel:nil,conditional:nil,
            check:{
                try await session.check()
                try GoogleDriveService.requireView(session.principal())
            },credential:{ throw ComponentAdapterError.denied })
    }

    func source() async throws -> HostFile {
        let file = try local(), scope = try await HostFiles.scope(file)
        let selected = try await HostFileVault.shared.resolve(input.field("handle"),scope:scope,action:"read")
        guard case .external(let pin) = selected.source, pin.name != nil,
              let grant = try HostFileSelection.grants(file.settings)["source"],
              grant.resource == root, grant.actions.contains("read"), grant.target == file.target,
              grant.binding == file.binding.id, grant.pin.root == pin.root,
              grant.pin.name == nil || grant.pin == pin,
              !GoogleDriveItem.desktopReference(selected.name),
              try GoogleDriveItem.leaf(input.field("name")).utf8.elementsEqual(selected.name.utf8),
              try input.field("digest").wholeMatch(of:/[0-9a-f]{64}/) != nil else { throw ComponentAdapterError.denied }
        guard selected.size <= GoogleDriveCatalog.uploadLimit else { throw ComponentAdapterError.limit }
        try await HostFiles.check(file,file:selected)
        return selected
    }

    func destination() async throws -> ComponentFilePin {
        let file = try local(), scope = try await HostFiles.scope(file)
        let directory = try input.field("directory"), name = try GoogleDriveItem.leaf(input.field("name"))
        try ComponentFilePin.validate(name)
        let selected = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard case .external(let pin) = selected.source, pin.name == nil,
              let grant = try HostFileSelection.grants(file.settings)["output"],
              grant.pin == pin, grant.resource == root, grant.actions == ["create"],
              grant.target == file.target, grant.binding == file.binding.id else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(file,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin
    }

    func save(_ data: Data, name: String) async throws -> CJ {
        _ = try await destination()
        let scope = try await HostFiles.scope(local())
        let token = try await HostFileVault.shared.issue(HostFile.stage(data,name:name),scope:scope)
        do {
            let args = try CJ.object(["directory":.string(input.field("directory")),"name":.string(name),"handle":.string(token)])
            let result = try await FileSaveHost.execute(local(args))
            await HostFileVault.shared.revoke(token)
            return result
        } catch {
            await HostFileVault.shared.revoke(token)
            throw error
        }
    }

    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = GoogleDriveService.routes.first(where:{ request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        let drive = try GoogleDrive(await route.authorize(request,transport:.init()))
        guard route.action == "create" else { return nil }
        let target = drive.root + (drive.folder.isEmpty ? "" : "/" + drive.folder)
        let description = "Google Drive · " + route.operation + " · " + target.debugDescription
        let args = request.input
        if drive.operation == "upload" {
            let source = try await drive.source()
            return try source.name.debugDescription + " (\(source.size) B, SHA-256 " + args.field("digest") +
                ") → " + description + " · " + args.field("folderVersion").debugDescription
        }
        let pin = try await drive.destination()
        let name = try args.field("name")
        let format = args["format"]?.stringValue.map { " · " + $0 } ?? ""
        return try description + "/" + args.field("id").debugDescription + " · " + args.field("version").debugDescription +
            format + " → " + pin.root.lastPathComponent.debugDescription + "/" + name.debugDescription
    }
}
