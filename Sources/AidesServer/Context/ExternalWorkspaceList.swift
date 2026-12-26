import AidesCore
import Foundation

extension ExternalWorkspaceGrant {
    /// The only arguments to a live read are an authorized selector and a
    /// host clock. Neither the search text nor prior hits are in this API.
    func list(_ resource: String?, access: WorkspaceReadAccess) async throws -> (CJ, WorkspaceMailIndex) {
        guard let store = access.store, resources.contains(resource) else { throw ComponentAdapterError.unavailable }
        let state = await store.snapshot()
        try check(access, in: state)
        let input = profile.input(resource: resource)
        guard let package = state.installed?[binding.component], let pageDefinition = package.definition(page),
              let viewEntry = package.manifest.views?.first(where: { $0.id == page.entry }),
              let output = operation["output"], let schema = operation["input"] else { throw ComponentAdapterError.denied }
        _ = try ComponentRead.entry(package, path: viewEntry.entry, registry: access.gateway.registry)
        try ComponentSchema.check(input, schema)

        let index = WorkspaceMailIndex()
        let result: CJ
        if profile.apple {
            let caller = access.request == nil ? "view" : "agent"
            guard let installation = package.installation, let generation = binding.generation,
                  let entry = package.manifest.connectors?.first(where: { $0.id == binding.entry }),
                  let route = AppleRoute.resolve(operation, caller: caller), route.accepts(input: input),
                  !route.requiresApproval else { throw ComponentAdapterError.denied }
            _ = try ComponentRead.entry(package, path: "component.json", registry: access.gateway.registry)
            _ = try ComponentRead.entry(package, path: entry.entry, registry: access.gateway.registry)
            let source = try AppleHost.selection(operation, caller: caller, binding: binding, settings: settings,
                                                 state: state, cloud: !access.local, target: device)
            let call = AppleInvocation(workspace: workspace, origin: access.device, host: state.devices?.host,
                approver: nil, target: device, area: binding.area, project: page.projects.first,
                component: package.manifest.id, installation: installation, binding: binding.id, generation: generation,
                resource: source.resource, profile: profile.rawValue, operation: profile.operation, input: input,
                mutation: false, caller: caller)
            result = try await AppleBroker.shared.execute(call, in: store) { current in
                try check(access, in: current)
            }
        } else {
            // No source-Area user, task or device is manufactured. The
            // authenticated device may list its own registered data sources.
            guard access.request == nil || access.handoff else { throw ComponentAdapterError.denied }
            let id = UUID()
            var fields: [String:CJ] = [
                "workspaceID": .id(workspace), "requestID": .id(id), "action": .string("invoke"),
                "area": .id(binding.area), "binding": .id(page.id), "version": .int(page.version),
                "operation": .string(profile.operation), "source": .string(dataSource),
                "readOnly": .bool(true), "input": input, "hostCapabilities": HostCapability.advertisement
            ]
            fields["presentationVersion"] = pageDefinition["presentationVersion"]
            fields["project"] = page.projects.first.map(CJ.id)
            let call = ComponentInvocation(device: access.device, source: .page(page), binding: binding,
                payload: .object(fields), settings: settings, id: id, store: store, gateway: access.gateway,
                host: access.host, areaEpoch: state.components.areaEpochs?[binding.area])
            let request = try call.workspaceList(operation, state: state) {
                try check(access, in: await store.snapshot())
            }
            try await request.check()
            result = try await WorkspaceMailIndex.$current.withValue(index) {
                #if DEBUG
                if let handler = ExternalWorkspaceAdapter.testService { return try await handler(request) }
                #endif
                return try await ServiceHost.execute(request, transport: profile == .googledrive
                    ? OAuthCoordinator.current.transport : .init())
            }
            try await request.check()
        }
        try Task.checkCancellation()
        try check(access, in: await store.snapshot())
        guard try JSONEncoder.sortedComponent(result).count <= 1 << 20 else { throw ComponentAdapterError.limit }
        try ComponentSchema.check(result, output)
        return (result, index)
    }
}
