import AidesCore
import Foundation
import Vapor

/// A workspace reader already has a verified host/store pair. Share the same
/// file-location resolver and ticket checks without opening another database.
protocol FileLocationServing: Sendable {
    var host: Host { get }
    var store: StateStore<ServerState> { get }
}

extension AidesService: FileLocationServing {}

extension FileLocationServing {
    func resolveFileLocation(_ reference: FileLocationReference, item: String?, device: UUID) async throws -> ResolvedFileLocation {
        try Task.checkCancellation()
        let desktops = await AppleBroker.shared.devices(in:store)
        let state = await store.snapshot()
        let locations = try state.fileLocations(workspace:reference.workspace, area:reference.area, project:reference.project,
                                                device:device, desktops:desktops)
        guard var current = locations.first(where: { $0.location.reference == reference }),
              current.location.status == .available else { throw ComponentAdapterError.denied }
        try current.check(in:state,device:device)
        current.item = try state.context.fileLocationTickets.item(item,reference:reference,device:device)
        return current
    }

    /// Invoke a real operation from its owning View. Clients supply neither
    /// page, connector, effect, caller, target nor fields for the adapter.
    func invokeLocation(_ resolved: ResolvedFileLocation, action: FileLocationAction,
                        input: CJ, id: UUID, device: UUID, delivery: ComponentDelivery) async throws -> CJ {
        let reference = resolved.location.reference
        let selector: FileLocationAction = resolved.provider == .webdav && action == .rename ? .move : action
        guard ![.read, .create, .select].contains(action), resolved.location.actions.contains(action),
              let operation = resolved.operations[selector],
              let name = operation.definition["id"]?.stringValue else { throw ComponentAdapterError.denied }
        let page = operation.page
        var payload: [String:CJ] = [
            "workspaceID":.id(reference.workspace), "area":.id(reference.area),
            "action":.string("invoke"), "requestID":.id(id), "binding":.id(page.id), "version":.int(page.version),
            "operation":.string(name), "source":.string(operation.source), "readOnly":.bool(operation.automatic),
            "input":input, "hostCapabilities":HostCapability.advertisement, "presentationVersion":operation.presentation
        ]
        payload["project"] = reference.project.map(CJ.id)
        let state = await store.snapshot()
        let registry = ComponentRegistry(workspace:host.directory)
        let invocation = ComponentInvocation(device:device, source:.page(page), binding:resolved.binding, payload:.object(payload),
            settings:resolved.settings, id:id, store:store, gateway:OperationGateway(registry:registry), host:host,
            areaEpoch:state.components.areaEpochs?[page.area], delivery:delivery, fileLocationGrant:operation.grant)
        guard try invocation.resolve(state,name:name) == operation.definition else { throw ComponentAdapterError.denied }
        return try await invocation.dispatch()
    }
}

extension FileLocationTickets {
    func item(_ key: String?, reference: FileLocationReference, device: UUID) throws -> ResolvedLocationItem? {
        try key.map { try resolve($0, reference:reference, device:device) }
    }
}

extension ResolvedFileLocation {
    /// HostFileVault enforces the same scope on every subsequent format read.
    /// Only a single chosen handle can be returned, never the output folder.
    func selection(for device:UUID, page destination:String?) async throws -> String {
        guard provider == .host, let item, let target = location.device,
              item.actions.contains(.select), location.actions.contains(.select),
              destination == nil || destination == page.id.uuidString,
              let grant = try HostFileSelection.grants(settings)["source"], grant.actions.contains("read"),
              let generation = binding.generation else { throw ComponentAdapterError.denied }
        let reference = location.reference
        let scope = HostFileScope(workspace:reference.workspace, installation:binding.component, package:packageKey,
                                  area:reference.area, epoch:areaEpoch, binding:binding.id, generation:generation,
                                  version:binding.version, device:device, target:target, resource:resource, caller:"view")
        let file = try await HostFileVault.shared.resolve(item.object,scope:scope,action:"read")
        guard case .external(let pin) = file.source, pin.identity == grant.pin.identity, pin.root == grant.pin.root,
              grant.pin.name == nil || pin == grant.pin, file.name.utf8.elementsEqual(item.name.utf8) else {
            throw ComponentAdapterError.denied
        }
        try pin.withParent { _ in }
        return item.object
    }
}
