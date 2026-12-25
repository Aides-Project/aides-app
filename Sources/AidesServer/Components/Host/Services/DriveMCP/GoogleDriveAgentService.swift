import AidesCore
import Foundation

/// Available only for a reviewed public AI-agent registration. A dedicated
/// OAuth client, separate from the human Google Drive connection, owns all
/// three read tools. No View, widget, script or background execution.
enum GoogleDriveAgentService: ServiceAdapter {
    static var routes: [ServiceRoute] {
        guard GoogleDriveAgentReview.available() else { return [] }
        return [route("find", ["query","cursor"]), route("details", ["id","version"]),
                route("extract", ["id","version"], read:true)]
    }

    private static func route(_ operation: String, _ inputs: Set<String>, read: Bool = false) -> ServiceRoute {
        let purpose = GoogleDrivePurpose.agent
        return .init(profile:purpose.rawValue, operation:operation, action:"read", origin:purpose.origin,
                     endpoint:.specialized, methods:["oauth"], scopes:read ? purpose.scopes : purpose.required,
                     callers:["agent"], inputs:inputs, requiresResource:false)
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard let review = GoogleDriveAgentReview.installed else { throw ComponentAdapterError.unavailable }
        do {
            return try await run(session, review:review)
        } catch {
            // This read-only route cannot have dispatched a mutation. In
            // particular a refusal is never an unknown write or retried.
            throw ComponentAdapterError.conflict
        }
    }

    private static func run(_ session: ServiceSession, review: GoogleDriveAgentReview) async throws -> CJ {
        let request = session.request, account = try session.principal(), binding = request.binding
        let state = await request.store.snapshot(), purpose = GoogleDrivePurpose.agent
        guard binding.entry == purpose.rawValue, binding.manual, !binding.eligible,
              account.entry == binding.entry, purpose.permits(account.scopes),
              let basis = request.mailBasis, basis.agentVersion == 1, [.mlx,.mock].contains(basis.target.provider),
              basis.selectedConnectors?.contains(binding.id) == true, basis.reviewer == nil,
              basis.method == nil, basis.target.connection == nil,
              let task = state.components.receipts[request.id]?["task"]?.uuid,
              var refs = state.context.mail[task]?.drive else { throw ComponentAdapterError.denied }
        let revision = refs.revision
        let valid: @Sendable (ServerState) throws -> Void = { state in
            try review.validate()
            guard let package = state.installed?[binding.component],
                  GoogleDriveContract.trusted(package,installation:account.installation),
                  let turn = state.context.mail[task], turn.driveUse != nil, turn.active(task,in:state), turn.binding == binding.id,
                  turn.drive.revision == revision, turn.pending.count == 1,
                  let payload = turn.pending[request.id]?["payload"], payload["input"] == request.input,
                  let receipt = state.components.receipts[request.id], receipt["status"] == .string("dispatching"),
                  receipt["device"]?.uuid == request.device, receipt["binding"]?.uuid == binding.id,
                  receipt["task"]?.uuid == task, receipt["source"] == .string("agent"),
                  receipt["digest"] == .string(try TaskBasis.fingerprint(payload)),
                  receipt["operation"] == .string(session.route.operation),
                  state.context.requests[task]?.deviceID == request.device,
                  let approver = receipt["approver"]?.uuid else { throw ComponentAdapterError.denied }
            try state.requirePairedDevice(approver)
            try state.requirePairedDevice(request.device)
            for responder in receipt["serviceApprovers"]?.list ?? [] {
                guard let id = responder.uuid else { throw ComponentAdapterError.denied }
                try state.requirePairedDevice(id)
            }
        }
        let check: @Sendable () async throws -> Void = {
            try await session.check()
            try await valid(request.store.snapshot())
        }
        try await check()
        let config = GmailMCPConfiguration(pins:review.pins, reviewedAt:review.firstObtained, ask:{ form in
            try await form.present(provider:"Google · Drive",account:account.name,request:request,task:task,check:check)
        }, quota:review.quota, lease:check)
        do {
            let client = try await WorkspaceMCPClient.drive(session,configuration:config)
            let result = try await refs.run(session.route.operation,input:request.input,call:client.callDrive)
            try await check()
            let updated = refs
            try await request.store.update { state in
                try valid(state)
                state.context.mail[task]?.drive = updated
            }
            return result
        } catch GmailMCPError.rateLimited(let wait) {
            try await check()
            var fields: [String:CJ] = ["status":.string("rateLimited"), "items":.array([])]
            if let wait { fields["retryAfter"] = .int(min(wait,86_400)) }
            return .object(fields)
        } catch DriveMCPError.restricted {
            try await check()
            return .object(["status":.string("restricted"), "items":.array([])])
        }
    }
}

extension ServerState {
    /// Disabled bindings are allowed to remain while an account is offline.
    /// A binding can never grant access to local resources or cloud models.
    func requireDriveAgentChoice(_ raw: CJ, binding: inout ComponentBinding) throws {
        let purpose = GoogleDrivePurpose.agent
        guard binding.entry == purpose.rawValue else { return }
        guard !binding.eligible, raw["resources"] == nil || raw["resources"] == .array([]),
              raw["configuration"] == nil || raw["configuration"] == .object([:]),
              raw["directoryToken"] == nil, raw["fileTokens"] == nil, raw["connector"] == nil,
              raw["dataset"] == nil, raw["slots"] == nil else { throw ComponentAdapterError.denied }
        binding.manual = true
        guard binding.enabled else { return }
        guard let key = raw["connection"]?.uuid, let row = components.connections[key],
              let account = try? HostAccount.decode(row), account.id == key, account.entry == binding.entry,
              account.installation.uuidString == binding.component, !account.expired,
              let operations = raw["operations"]?.strings, operations.contains("find"),
              Set(operations).count == operations.count, operations.count == raw["operations"]?.list.count,
              operations.allSatisfy({ name in
                  GoogleDriveAgentService.routes.contains { $0.operation == name && $0.scopes.isSubset(of:account.scopes) }
              }) else { throw ComponentAdapterError.denied }
        try account.validateOwner(in:self)
        try account.validateAuthorization(in:self)
    }
}
