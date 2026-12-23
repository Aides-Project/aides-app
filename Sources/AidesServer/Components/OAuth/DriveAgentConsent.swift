import AidesCore
import Foundation

/// A standalone, user-initiated grant to the Agent project. It cannot attach
/// files to an account, change a binding or dispatch an Agent operation.
actor DriveAgentConsent {
    static let shared = DriveAgentConsent()
    private let lifetime: Duration
    private var pending = [UUID:Pending]()

    init(lifetime: Duration = .seconds(300)) {
        self.lifetime = min(lifetime,.seconds(300))
    }

    private struct Pending: Sendable {
        let store: StateStore<ServerState>
        let device: UUID
        let owner: UUID
        let credentials: [String:UUID]
        let context: CJ
        let generation: UUID
        let picker: GoogleDrivePicker
        let deadline: ContinuousClock.Instant
        var cleanup: Task<Void,Never>?
        var exchange: Task<Void,any Error>?

        func validate(_ state: ServerState, gateway: OperationGateway) throws {
            try Task.checkCancellation()
            let principal = try gateway.policy.page(device,in:state)
            guard ContinuousClock.now < deadline, context["workspaceID"]?.uuid == principal.workspace,
                  try HostAccount.custodian(in:state) == owner,
                  credentials == state.tokenOwners.filter({ $0.value == device || $0.value == owner }),
                  context["revision"]?.intValue == (state.contextRevision ?? 0),
                  try GoogleDrivePicker.reviewedAgentClient() == picker.client,
                  let area = context["area"]?.uuid, let installation = context["installation"]?.uuid,
                  let package = state.installed?[installation.uuidString], package.generation == generation,
                  GoogleDriveContract.trusted(package,installation:installation),
                  let connector = package.manifest.connectors?.first(where:{ $0.id == GoogleDrivePurpose.agent.rawValue }),
                  let body = package.definitions?[connector.entry], let minimum = package.manifest.minAidesVersion,
                  body["operations"]?.list.contains(where:{ $0["id"] == .string("find") }) == true
            else { throw ComponentAdapterError.denied }
            try state.requireMember(installation.uuidString,in:area)
            try package.requireClient(context)
            try GoogleDriveContract.validate(body,entry:connector.id,minimum:minimum)
            try gateway.registry.verifyContents(package)
        }
    }

    private func discard(_ id: UUID) {
        let ticket = pending.removeValue(forKey:id)
        ticket?.cleanup?.cancel()
        ticket?.exchange?.cancel()
    }

    func invalidate(in store: StateStore<ServerState>, device: UUID) {
        for (id,ticket) in pending where ticket.store === store && (ticket.device == device || ticket.owner == device) {
            discard(id)
        }
    }

    func manage(_ request: CJ, gateway: OperationGateway, device: UUID, service: AidesService) async throws -> CJ {
        let state = await service.store.snapshot()
        let principal = try gateway.policy.page(device,in:state)
        guard service.host.directory == gateway.registry.workspace, request["workspaceID"]?.uuid == principal.workspace,
              let fields = request.objectValue else { throw ComponentAdapterError.denied }
        let required: Set<String> = ["workspaceID","area","installation","revision","hostCapabilities"]
        let context = CJ.object(fields.filter { required.contains($0.key) })
        switch request["action"] {
        case .string("googleDriveAgentPickerStart"):
            guard Set(fields.keys) == required.union(["action","port"]), let port = request["port"]?.intValue,
                  let installation = request["installation"]?.uuid,
                  let generation = state.installed?[installation.uuidString]?.generation,
                  try JSONEncoder().encode(context).count <= 65_536 else { throw ComponentAdapterError.invalid }
            let sessions = pending.values.filter { $0.store === service.store }
            guard sessions.count < 64, sessions.filter({ $0.device == device }).count < 8
            else { throw ComponentAdapterError.conflict }
            let owner = try HostAccount.custodian(in:state)
            let picker = try GoogleDrivePicker(port:port,purpose:.agent)
            let id = UUID(), deadline = ContinuousClock.now + lifetime
            var ticket = Pending(store:service.store,device:device,owner:owner,
                credentials:state.tokenOwners.filter { $0.value == device || $0.value == owner },
                context:context,generation:generation,picker:picker,deadline:deadline)
            try ticket.validate(state,gateway:gateway)
            let url = try picker.authorization()
            ticket.cleanup = Task.detached { [weak self] in
                do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                await self?.discard(id)
            }
            pending[id] = ticket
            return .object(["flow":.id(id),"authorization":.string(url.absoluteString)])
        case .string("googleDriveAgentPickerFinish"), .string("googleDriveAgentPickerCancel"):
            let cancel = request["action"] == .string("googleDriveAgentPickerCancel")
            guard Set(fields.keys) == required.union(cancel ? ["action","flow"] : ["action","flow","response"]),
                  let id = request["flow"]?.uuid else { throw ComponentAdapterError.invalid }
            guard let ticket = pending[id] else {
                if cancel { return .object([:]) }
                throw ComponentAdapterError.denied
            }
            guard ticket.store === service.store, ticket.device == device, ticket.context == context
            else { throw ComponentAdapterError.denied }
            if cancel { discard(id); return .object([:]) }
            guard ticket.exchange == nil else { throw ComponentAdapterError.denied }
            defer { discard(id) }
            try ticket.validate(state,gateway:gateway)
            let response = try ticket.picker.parse(request.field("response"))
            if response == .denied { return .object(["denied":.bool(true)]) }
            let task = Task {
                try await ticket.picker.submitAgentGrant(response,transport:OAuthCoordinator.current.transport) {
                    try ticket.validate(await ticket.store.snapshot(),gateway:gateway)
                }
            }
            pending[id]?.exchange = task
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try ticket.validate(await ticket.store.snapshot(),gateway:gateway)
            guard pending[id] != nil else { throw ComponentAdapterError.denied }
            return .object(["submitted":.bool(true)])
        default: throw ComponentAdapterError.invalid
        }
    }
}
