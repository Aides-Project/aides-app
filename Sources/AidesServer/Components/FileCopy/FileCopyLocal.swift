import AidesCore
import Darwin
import Foundation

extension FileCopyEndpoint {
    func local(_ operation: FileCopyOperation, at location: ResolvedFileLocation) async throws -> FileCopyResult {
        switch operation {
        case .read:
            let handle = try await location.selection(for:scope.origin,page:nil)
            let input = CJ.object(["handle":.string(handle),"transfer":.bool(true)])
            try await validateLocalOperation(.read,at:location,input:input)
            guard let generation = location.binding.generation, let target = location.location.device,
                  let grant = try HostFileSelection.grants(location.settings)["source"],
                  grant.actions.isSuperset(of:["read","transfer"]) else { throw ComponentAdapterError.denied }
            let key = HostFileScope(workspace:scope.plan.source.workspace,installation:location.binding.component,
                package:location.packageKey,area:location.binding.area,epoch:location.areaEpoch,binding:location.binding.id,
                generation:generation,version:location.binding.version,device:scope.origin,target:target,
                resource:location.resource,caller:"view")
            let file = try await HostFileVault.shared.resolve(handle,scope:key,action:"transfer")
            guard file.size == scope.size, file.actions.contains("read"), case .external = file.source else {
                throw ComponentAdapterError.denied
            }
            try check(await service.store.snapshot())
            let data = try file.chunk(0..<scope.size)
            _ = try await HostFileVault.shared.resolve(handle,scope:key,action:"transfer")
            return .content(data)
        case .inspect(let name):
            let output = try await outputFolder(location,name:name)
            return try FileSaveDisk.checked {
                try output.withParent { fd in
                    try FileSaveDisk.vacant(name,in:fd)
                    return .folder(version:try Self.version(fd))
                }
            }
        case .create(let name, let version, let data):
            let output = try await outputFolder(location,name:name)
            return try await saveCopy(data,name:name,version:version,to:output)
        }
    }

    private func validateLocalOperation(_ action: FileLocationAction, at location: ResolvedFileLocation,
                                        input: CJ) async throws {
        let state = await service.store.snapshot()
        guard let info = location.operations[action], info.definition["execution"]?["action"] == .string(action.rawValue),
              info.definition["execution"]?["capability"] == .string("file"),
              let package = state.installed?[location.binding.component],
              let entry = package.manifest.connectors?.first(where:{ $0.id == location.binding.entry }) else {
            throw ComponentAdapterError.denied
        }
        let call = try invocation(location,info:info,input:input,state:state)
        _ = try call.hostGrant(info.definition,in:state)
        _ = try ComponentRead.entry(package,path:"component.json",registry:call.gateway.registry)
        _ = try ComponentRead.entry(package,path:entry.entry,registry:call.gateway.registry)
    }

    private func outputFolder(_ location: ResolvedFileLocation, name: String) async throws -> ComponentFilePin {
        guard location.item == nil, let grant = try HostFileSelection.grants(location.settings)["output"],
              grant.target == scope.host, grant.resource == location.resource, grant.binding == location.binding.id,
              grant.area == location.binding.area, grant.installation == location.binding.component,
              grant.entry == location.binding.entry, grant.actions == ["create"], grant.pin.name == nil,
              grant.pin.root.lastPathComponent == location.location.outputRoot else { throw ComponentAdapterError.denied }
        // Validate the declared View's copy schema. These private placeholders
        // grant no file access. The only live authority is the sealed plan.
        let row = CJ.object(["handle":.string(Host.token()),"directory":.string(Host.token()),"name":.string(name)])
        try await validateLocalOperation(.create,at:location,input:.object(["items":.array([row])]))
        return grant.pin
    }

    private static func version(_ fd: Int32) throws -> String {
        var info = stat()
        guard fstat(fd,&info) == 0 else { throw ComponentAdapterError.conflict }
        return FileSaveDisk.stamp(info) + ":\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    private func saveCopy(_ data: Data, name: String, version: String, to folder: ComponentFilePin) async throws -> FileCopyResult {
        let digest = ComponentAdapterHost.digest(data)
        try check(await service.store.snapshot())
        let (draft, stamp) = try FileSaveDisk.checked {
            try folder.withParent { fd in
                guard try Self.version(fd) == version else { throw ComponentAdapterError.conflict }
                try FileSaveDisk.vacant(name,in:fd)
                let draft = try FileSaveDisk.Draft(parent:fd)
                do { return (draft,try Self.version(fd)) }
                catch { draft.discard(); throw error }
            }
        }
        defer { draft.discard() }
        try draft.write(data)
        let verified = try draft.verify(size:data.count,digest:digest)
        try check(await service.store.snapshot())
        try FileSaveDisk.checked {
            try folder.withParent { fd in
                guard try Self.version(fd) == stamp else { throw ComponentAdapterError.conflict }
                try draft.install(parent:fd,name:name,verified:verified,replacing:nil)
            }
        }
        do {
            try check(await service.store.snapshot())
            let child = try folder.withParent { try folder.child(name,at:$0) }
            guard child.size == data.count, try child.chunk(0..<child.size) == data else {
                throw ComponentAdapterError.unknown
            }
            return .verified(digest:digest)
        } catch { throw ComponentAdapterError.unknown }
    }
}
