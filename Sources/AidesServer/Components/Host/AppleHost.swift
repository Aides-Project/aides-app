import AidesCore
import Foundation

/// Constructed only by the explicit, two-ended file transfer path below.
/// An ordinary component invocation must never receive or provide raw bytes.
struct AppleFileTransferGrant: Sendable {
    let approver: UUID?
    let check: @Sendable (ServerState) throws -> Void

    fileprivate init(approver: UUID?, check: @escaping @Sendable (ServerState) throws -> Void) {
        self.approver = approver
        self.check = check
    }
}

struct AppleHost: Sendable {
    let invocation: ComponentInvocation
    let grant: String
    let source: AppleSourceGrant
    let route: AppleRoute
    let project: UUID?

    static func matches(_ execution: CJ?) -> Bool {
        execution?["adapter"] == .string("host") && execution?["capability"] == .string("apple")
    }

    static func selection(_ op: CJ, caller: String, binding: ComponentBinding, settings: CJ,
                          state: ServerState, cloud: Bool = false, target: UUID? = nil) throws -> AppleSourceGrant {
        guard let route = AppleRoute.resolve(op, caller:caller),
              let package = state.installed?[binding.component], package.storageKey == binding.component,
              let minimum = package.manifest.minAidesVersion, try !PackageContract.precedes(minimum, AppleRoute.minimum)
        else { throw ComponentAdapterError.denied }
        _ = try package.appleProvenance()
        return try AppleSourceGrant(settings:settings, binding:binding, profile:route.profile, operation:route.operation,
                                    cloud:cloud, target:target, state:state)
    }

    init(_ call: ComponentInvocation, op: CJ, grant: String, state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        guard let route = AppleRoute.resolve(op, caller:call.source.name), route.accepts(input:call.input),
              let workspace = state.workspaceID, let package = state.installed?[call.binding.component],
              let readOnly = call.payload["readOnly"]?.boolValue, !readOnly || !route.requiresApproval,
              call.appleTransfer != nil || route.profile != "apple.files" || !["read", "create"].contains(route.operation)
        else { throw denied }
        if route.profile == MapControl.profile {
            guard !readOnly, MapProjection.accepts(operation: route.operation, input: call.input) else { throw denied }
            if case .page(let page) = call.source {
                guard page.kind == .view, let definition = package.definition(page),
                      MapControl.declared(definition), call.payload["source"] == .string(route.operation)
                else { throw denied }
            }
        }
        let cloud: Bool, target: UUID?, project: UUID?
        switch call.source {
        case .page(let page):
            project = call.payload["project"]?.uuid
            cloud = false
            target = nil
            if route.profile == "apple.weather" {
                guard readOnly, page.projects.isEmpty, call.payload["input"] == .object([:]),
                      package.definition(call.binding)?["operations"]?.arrayValue == [op],
                      let definition = package.definition(page), AppleRoute.acceptsWeatherPage(definition)
                else { throw denied }
            }
            let key = readOnly ? "dataSources" : "actions"
            guard call.payload["workspaceID"] == .id(workspace),
                  call.payload["project"] == nil || project != nil,
                  call.payload["requestID"] == .id(call.id), call.payload["binding"] == .id(page.id),
                  call.payload["action"] == .string("invoke"),
                  page.projects.isEmpty || page.projects.contains(where:{ $0 == project }),
                  page.kind != .widget || (readOnly && page.projects.isEmpty &&
                    state.components.widgetLayout?[page.id]?["hidden"] != .bool(true)),
                  let action = call.payload["source"]?.stringValue,
                  package.definition(page)?[key]?.list.contains(where:{
                      $0["id"] == .string(action) && $0["operation"] == .string(route.operation)
                  }) == true else { throw denied }
        case .agent(let request):
            guard let basis = request.basis, request.scope.workspaceID == workspace,
                  request.deviceTurn?.clarify != true else { throw denied }
            project = request.scope.projectID
            cloud = !basis.target.provider.isLocal
            target = request.deviceTurn?.target
        case .rule: throw denied
        }
        if let project { _ = try state.chatArea(call.binding.area,projectID:project) }
        guard call.binding.projects.isEmpty || call.binding.projects.contains(where:{ $0 == project }) else { throw denied }
        if let transfer = call.appleTransfer {
            guard route.profile == "apple.files", ["read", "create", "details"].contains(route.operation),
                  route.operation == "details" || transfer.approver != nil else { throw denied }
            if let approver = transfer.approver { try state.requirePairedDevice(approver) }
            try transfer.check(state)
        }
        self.invocation = call
        self.grant = grant
        self.project = project
        self.route = route
        source = try Self.selection(op, caller:call.source.name, binding:call.binding, settings:call.settings,
                                    state:state, cloud:cloud, target:target)
    }

    /// The bound installation and participant identities are checked on every
    /// broker transition, including the last check immediately before execution.
    private func validate(_ state: ServerState, op: CJ, approver: UUID?) throws {
        let call = invocation
        guard try call.resolve(state, name:route.operation) == op,
              try call.hostGrant(op,in:state) == grant else { throw ComponentAdapterError.denied }
        if let approver { try state.requirePairedDevice(approver) }
        if let transfer = call.appleTransfer {
            guard transfer.approver == approver else { throw ComponentAdapterError.denied }
            try transfer.check(state)
        } else if ComponentInvocation.needsApproval(op,payload:call.payload) {
            guard let approver, let row = state.components.receipts[call.id],
                  row["apple"] == .bool(true), row["status"] == .string("dispatching"),
                  row["device"] == .id(call.device), row["approver"] == .id(approver),
                  row["executionDevice"] == .id(source.device), row["hostGrant"] == .string(grant),
                  row["binding"] == .id(call.binding.id), row["operation"] == .string(route.operation),
                  row["digest"] == .string(try TaskBasis.fingerprint(call.payload))
            else { throw ComponentAdapterError.denied }
        }
    }

    static func execute(_ request: HostRequest) async throws -> CJ {
        guard let host = request.apple, request.target == host.source.device, request.selector == "apple",
              request.profile == host.route.profile, request.action == host.route.action,
              request.caller == host.invocation.source.name, request.id == host.invocation.id,
              request.input == host.invocation.input, request.device == host.invocation.device,
              request.binding.id == host.invocation.binding.id else { throw ComponentAdapterError.denied }
        return try await host.execute(request.operation)
    }

    private func execute(_ op: CJ) async throws -> CJ {
        let call = invocation
        let state = await call.store.snapshot()
        let reviewing = ComponentInvocation.needsApproval(op,payload:call.payload)
        let approver = call.appleTransfer?.approver ?? (reviewing ? state.components.receipts[call.id]?["approver"]?.uuid : nil)
        try validate(state, op:op, approver:approver)
        guard let workspace = state.workspaceID, let package = state.installed?[call.binding.component],
              let installation = package.installation, let generation = call.binding.generation,
              !route.requiresApproval || approver != nil, var fields = call.input.objectValue
        else { throw ComponentAdapterError.denied }
        fields["resource"] = nil
        let execution = AppleInvocation(id:call.id, workspace:workspace, origin:call.device, host:state.devices?.host,
            approver:approver, target:source.device, area:call.binding.area, project:project,
            component:package.manifest.id, installation:installation, binding:call.binding.id, generation:generation,
            resource:source.resource, profile:route.profile, operation:route.operation, input:.object(fields),
            mutation:route.requiresApproval, caller:call.source.name)
        let scope = OperationScope(workspace:workspace, device:call.device, area:call.binding.area, project:project)
        func audit(_ outcome: OperationAudit.Outcome) {
            call.gateway.record(.init(scope:scope, id:call.id, action:route.profile + "." + route.operation,
                                      fingerprint:grant, outcome:outcome, target:source.device))
        }
        do {
            try Task.checkCancellation()
            var pageKey: String?
            if route.profile == "apple.translation", case .page(let page) = call.source, page.kind == .view {
                pageKey = try state.applePageKey(call.id, operation:route.operation, device:call.device, project:project,
                                                 page:page,binding:call.binding)
            }
            let result = try await AppleBroker.shared.execute(execution, in:call.store, pageKey:pageKey) { current in
                try validate(current, op:op, approver:approver)
            }
            try validate(await call.store.snapshot(), op:op, approver:approver)
            guard let output = op["output"], result.objectValue != nil,
                  try JSONEncoder.sortedComponent(result).count <= 1 << 20 else { throw ComponentAdapterError.limit }
            try ComponentSchema.check(result,output)
            if route.profile == MapControl.profile, MapProjection(operation: route.operation, data: result) == nil {
                throw ComponentAdapterError.invalid
            }
            audit(.completed)
            return result
        } catch {
            audit(.failed)
            throw error
        }
    }

    func destination(in state: ServerState) throws -> String {
        guard let package = state.installed?[invocation.binding.component] else { throw ComponentAdapterError.denied }
        func machine(_ id: UUID) -> String {
            let name = state.devices?.profiles.first(where:{ $0.id == id })?.alias
                ?? state.app.devices.first(where:{ $0.id == id })?.name ?? ""
            return String(name.filter { !$0.isNewline }.prefix(100)) + " [" + id.uuidString.prefix(8) + "]"
        }
        var lines = [machine(invocation.device) + " → " + machine(source.device),
                     package.manifest.name + " " + package.manifest.version + " · " + route.profile + " · " + route.operation]
        if case .agent(let request) = invocation.source, let model = request.basis?.target {
            lines.append((model.provider.isLocal ? "Local" : model.provider.rawValue) + " · " + model.identifier)
        }
        if let notice = appleNotice { lines.append(notice) }
        return lines.joined(separator:"\n")
    }

    /// System writes can leave the device even with a local model.
    /// Include the exact English warning in the signed-off summary too.
    var appleNotice: String? { Self.impact(route, input:invocation.input) }

    static func impact(_ route: AppleRoute, input: CJ) -> String? {
        if route.profile == MapControl.profile {
            switch route.operation {
            case "locate": return "Request the selected Mac’s location once. You can choose a point manually instead."
            case "open": return "Open this point in Apple Maps on the selected Mac."
            default: return "Send this request to Apple Maps from the selected Mac."
            }
        }
        guard route.requiresApproval else { return nil }
        if route.profile == "apple.shortcuts", route.operation == "run" {
            return "Aides cannot verify this shortcut’s steps or destinations. It may send data externally or change files. Review its current steps before approving this run."
        }
        if route.profile == "apple.notes" {
            return route.operation == "open" ? "Notes will open on the selected Mac." :
                "Changes to Apple Notes may sync to other devices."
        }
        if route.profile == "apple.reminders" {
            let warning = "Apple Reminders handles alerts. Changes may sync to other devices and be visible to anyone sharing the list."
            switch route.operation {
            case "complete": return warning + "\nCompleting a repeating reminder may create the next occurrence."
            case "delete": return warning + "\nDeleting a repeating reminder may affect future occurrences."
            default: return warning
            }
        }
        guard route.profile == "apple.calendar" else { return nil }
        let warning = "Changes may sync to other devices and notify people who share the calendar."
        if route.operation == "create" { return warning }
        switch input["span"] {
        case .string("this"): return "This occurrence only\n" + warning
        case .string("future"): return "This occurrence and all following occurrences\n" + warning
        default: return warning
        }
    }

    static let noteReviewLimit = 2 * AppleNoteText.limit + 8192

    func review() throws -> String {
        // Show exactly the fields that cross the bridge. A truncated or
        // reformatted value is not a substitute for reviewing the change.
        var fields = invocation.input.objectValue ?? [:]
        fields["resource"] = nil
        let bytes = try JSONEncoder.sortedComponent(.object(fields))
        // Include even the most heavily escaped 64 KiB note, plus the
        // opaque identity, title and revision. Never truncate the review.
        let limit: Int
        if route.profile == "apple.notes", ["create", "update", "append"].contains(route.operation) {
            guard let text = invocation.input["text"]?.stringValue, AppleNoteText.accepts(text)
            else { throw ComponentAdapterError.invalid }
            limit = Self.noteReviewLimit
        } else { limit = 32_000 }
        guard bytes.count <= limit else { throw ComponentAdapterError.limit }
        return String(decoding:bytes, as:UTF8.self) + "\nSHA-256 " + ComponentAdapterHost.digest(bytes)
    }
}

extension AidesService {
    /// Internal transfer steps share the copy plan's business approval. A
    /// second dialog cannot authorize raw bytes via the generic page route.
    func transferAppleFile(id: UUID, page: ComponentBinding, binding: ComponentBinding, device: UUID,
                           approver: UUID?, project: UUID?, operation: String, input: CJ,
                           check: @escaping @Sendable (ServerState) throws -> Void) async throws -> CJ {
        let state = await store.snapshot()
        try check(state)
        if let approver { try state.requirePairedDevice(approver) }
        guard let workspace = state.workspaceID, ["read", "create", "details"].contains(operation),
              operation == "details" || approver != nil, page.kind == .view,
              let package = state.installed?[binding.component], let definition = package.definition(page),
              let settings = state.components.settings[binding.id]
        else { throw ComponentAdapterError.denied }
        let automatic = operation == "details" && definition["dataSources"]?.list.contains(where:{
            $0["operation"] == .string(operation)
        }) == true
        let actions = definition[automatic ? "dataSources" : "actions"]?.list ?? []
        guard let source = actions.first(where:{ $0["operation"] == .string(operation) })?["id"]
        else { throw ComponentAdapterError.denied }
        var fields: [String:CJ] = ["action":.string("invoke"), "workspaceID":.id(workspace), "area":.id(binding.area),
            "binding":.id(page.id), "version":.int(page.version), "operation":.string(operation), "source":source,
            "requestID":.id(id), "input":input, "readOnly":.bool(automatic), "hostCapabilities":HostCapability.advertisement]
        fields["presentationVersion"] = definition["presentationVersion"] ?? .int(NativePresentation.version)
        fields["project"] = project.map(CJ.id)
        let call = ComponentInvocation(device:device, source:.page(page), binding:binding, payload:.object(fields),
            settings:settings, id:id, store:store, gateway:OperationGateway(registry:ComponentRegistry(workspace:host.directory)),
            host:host, areaEpoch:state.components.areaEpochs?[binding.area],
            appleTransfer:AppleFileTransferGrant(approver:approver,check:check))
        let op = try call.resolve(state,name:operation)
        guard AppleRoute.resolve(op,caller:"view")?.profile == "apple.files" else { throw ComponentAdapterError.denied }
        return try await call.executeHost(op,state:state,grant:call.hostGrant(op,in:state))
    }
}
