import AidesCore
import Foundation

/// A gateway-only step. No public page, widget or agent can pass bytes here.
struct FileCopyEndpoint: Sendable {
    #if DEBUG
    // Provider tests use the existing loopback-only TLS transport.
    @TaskLocal static var transport = ServiceTransport()
    #else
    private static let transport = ServiceTransport()
    #endif

    let service: AidesService
    let scope: FileCopyScope
    let id: UUID
    let approver: UUID?
    let check: @Sendable (ServerState) throws -> Void

    func perform(_ operation: FileCopyOperation) async throws -> FileCopyResult {
        let location: ResolvedFileLocation
        let action: FileLocationAction
        switch operation {
        case .inspect(let name):
            guard name.utf8.elementsEqual(scope.plan.name.utf8) else { throw ComponentAdapterError.denied }
            location = scope.target
            action = location.provider == .apple ? .details : .browse
        case .read:
            guard approver != nil else { throw ComponentAdapterError.denied }
            location = scope.source
            action = .read
        case .create(let name, let version, let bytes):
            guard approver != nil, bytes.count == scope.size, !version.isEmpty,
                  name.utf8.elementsEqual(scope.plan.name.utf8) else { throw ComponentAdapterError.denied }
            location = scope.target
            action = .create
        }
        guard let operationInfo = location.operations[action], operationInfo.page.kind == .view,
              location.location.actions.contains(action) else { throw ComponentAdapterError.denied }
        try check(await service.store.snapshot())
        let result: FileCopyResult
        switch location.provider {
        case .host: result = try await local(operation, at:location)
        case .apple: result = try await apple(operation,at:location,info:operationInfo)
        case .onedrive,.googledrive,.webdav,.dropbox:
            result = try await external(operation,at:location,info:operationInfo)
        }
        try check(await service.store.snapshot())
        return result
    }

    func invocation(_ location: ResolvedFileLocation, info: LocationOperation, input: CJ,
                    state: ServerState) throws -> ComponentInvocation {
        try check(state)
        let page = info.page, reference = location.location.reference
        guard let name = info.definition["id"]?.stringValue else { throw ComponentAdapterError.denied }
        var fields: [String:CJ] = [
            "workspaceID":.id(reference.workspace),"area":.id(reference.area),
            "action":.string("invoke"),"requestID":.id(id),"binding":.id(page.id),"version":.int(page.version),
            "operation":.string(name),"source":.string(info.source),"readOnly":.bool(info.automatic),
            "input":input,"hostCapabilities":HostCapability.advertisement,"presentationVersion":info.presentation
        ]
        fields["project"] = reference.project.map(CJ.id)
        let registry = ComponentRegistry(workspace:service.host.directory)
        let call = ComponentInvocation(device:scope.origin,source:.page(page),binding:location.binding,payload:.object(fields),
            settings:location.settings,id:id,store:service.store,gateway:OperationGateway(registry:registry),host:service.host,
            areaEpoch:location.areaEpoch,reviewer:approver,fileLocationGrant:info.grant)
        guard try call.resolve(state,name:name) == info.definition else { throw ComponentAdapterError.denied }
        return call
    }

    private func external(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                          info: LocationOperation) async throws -> FileCopyResult {
        let name = try info.definition.field("id")
        let matches = ServiceHost.adapters.compactMap { $0 as? any FileCopyService.Type }.flatMap { adapter in
            adapter.routes.filter { $0.profile == location.provider.rawValue && $0.operation == name }.map { (adapter,$0) }
        }
        guard matches.count == 1, let (adapter,route) = matches.first else { throw ComponentAdapterError.unavailable }
        switch operation {
        case .inspect: guard route.action == "read", name == "browse" else { throw ComponentAdapterError.denied }
        case .read: guard ["read","download"].contains(name) else { throw ComponentAdapterError.denied }
        case .create: guard route.action == "create", ["upload","create"].contains(name) else { throw ComponentAdapterError.denied }
        }
        return try await adapter.copyFile(operation,at:location) { input in
            let state = await service.store.snapshot()
            let call = try invocation(location,info:info,input:input,state:state)
            let request = try call.transferHostRequest(info.definition,state:state) {
                try check(await service.store.snapshot())
            }
            guard request.selector == location.resource else { throw ComponentAdapterError.denied }
            try await request.check()
            return try await route.authorize(request,transport:Self.transport)
        }
    }

    private func apple(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                       info: LocationOperation) async throws -> FileCopyResult {
        let item = location.item
        let action: String, input: CJ
        switch operation {
        case .inspect:
            action = "details"
            input = .object(["id":.string(item?.object ?? ""),"version":.string(item?.version ?? "")])
        case .read:
            guard let item else { throw ComponentAdapterError.denied }
            action = "read"
            input = .object(["id":.string(item.object),"version":.string(item.version)])
        case .create(let name,let version,let data):
            action = "create"
            input = .object(["folder":.string(location.directory),"version":.string(version),"name":.string(name),
                             "bytes":.string(data.base64EncodedString()),"digest":.string(ComponentAdapterHost.digest(data))])
        }
        guard info.definition["id"] == .string(action) else { throw ComponentAdapterError.denied }
        let output = try await service.transferAppleFile(id:id,page:info.page,binding:location.binding,device:scope.origin,
            approver:approver,project:scope.plan.source.project,operation:action,input:input,check:check)
        return try Self.appleResult(output,operation:operation,item:item,size:scope.size)
    }

    static func appleResult(_ output: CJ, operation: FileCopyOperation, item: ResolvedLocationItem?,
                            size: Int) throws -> FileCopyResult {
        switch operation {
        case .inspect:
            guard output["kind"] == .string("folder"), let stamp = output["version"]?.stringValue, !stamp.isEmpty,
                  item == nil || (item?.object == output["id"]?.stringValue && item?.version == stamp)
            else { throw ComponentAdapterError.conflict }
            return .folder(version:stamp)
        case .read:
            guard let item, output["version"] == .string(item.version), output["size"] == .int(size),
                  let encoded = output["bytes"]?.stringValue, encoded.utf8.count <= FileCopyPlan.maximumBytes * 4 / 3,
                  let bytes = Data(base64Encoded:encoded), bytes.count == size,
                  output["digest"] == .string(ComponentAdapterHost.digest(bytes)) else { throw ComponentAdapterError.conflict }
            return .content(bytes)
        case .create(let name, _, let bytes):
            let digest = ComponentAdapterHost.digest(bytes)
            guard output["kind"] == .string("file"), output["name"]?.stringValue?.utf8.elementsEqual(name.utf8) == true,
                  output["size"] == .int(size), output["version"]?.stringValue?.isEmpty == false,
                  output["digest"] == .string(digest) else { throw ComponentAdapterError.unknown }
            return .verified(digest:digest)
        }
    }
}
