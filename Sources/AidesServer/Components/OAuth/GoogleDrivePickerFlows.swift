import AidesCore
import Foundation

/// Paired management only. No component route, model tool, account creation,
/// persistent ticket or automatic binding is exposed by a successful pick.
actor GoogleDrivePickerFlows {
    static let shared = GoogleDrivePickerFlows()
    private let lifetime: Duration
    private var pending = [UUID:Pending]()

    init(lifetime: Duration = .seconds(300)) {
        self.lifetime = min(lifetime,.seconds(300))
    }

    private struct Pending: Sendable {
        let store: StateStore<ServerState>
        let device: UUID
        let credentials: [String:UUID]
        let context: CJ
        let account: HostAccount
        let generation: UUID
        let lease: UUID
        let picker: GoogleDrivePicker
        let deadline: ContinuousClock.Instant
        let cleanup: Task<Void,Never>
        var exchange: Task<CJ,any Error>?

        func validate(_ state: ServerState, gateway: OperationGateway) throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, try GoogleDrivePicker.reviewedClient() == picker.client,
                  credentials == state.tokenOwners.filter({ $0.value == device || $0.value == account.owner }),
                  try gateway.googleDriveAccount(context,device:device,state:state) == account,
                  state.installed?[account.installation.uuidString]?.generation == generation,
                  try state.connectionLease(account.id) == lease else { throw ComponentAdapterError.denied }
        }

        func complete(_ response: GoogleDrivePicker.Response, gateway: OperationGateway,
                      service: AidesService) async throws -> CJ {
            let check: @Sendable () async throws -> Void = {
                try validate(await store.snapshot(),gateway:gateway)
            }
            return try await AccountConnectionWork.shared.run(in:store,connection:account.id) {
                let auth = OAuthCoordinator.current
                let secret = try await auth.credential(account,host:service.host,store:store,check:check)
                guard secret.oauth?.client == picker.client, secret.oauth?.verifiedSubject == account.subject
                else { throw ComponentAdapterError.denied }
                let id = try await picker.verify(response,existing:secret.access,transport:auth.transport) {
                    try await check()
                    guard !secret.expired,
                          try HostAccountVault(host:service.host).read(account).version == secret.version
                    else { throw ComponentAdapterError.denied }
                }
                return .object(["selectedID":.string(id)])
            }
        }
    }

    private func discard(_ id: UUID) {
        let ticket = pending.removeValue(forKey:id)
        ticket?.cleanup.cancel()
        ticket?.exchange?.cancel()
    }

    /// Only discard attempts that predate the committed revocation. A
    /// simultaneous resume or a new login may already hold a different lease.
    func invalidate(in store: StateStore<ServerState>, device: UUID? = nil) async {
        let candidates = pending.filter { $0.value.store === store }
        guard !candidates.isEmpty else { return }
        let current = await store.snapshot()
        for (id,ticket) in candidates where ticket.device == device || ticket.account.owner == device ||
            (try? current.connectionLease(ticket.account.id)) != ticket.lease {
            discard(id)
        }
    }

    func manage(_ input: CJ, gateway: OperationGateway, device: UUID, service: AidesService) async throws -> CJ {
        let state = await service.store.snapshot()
        let scope = try gateway.policy.page(device,in:state)
        guard input["workspaceID"]?.uuid == scope.workspace, service.host.directory == gateway.registry.workspace,
              let values = input.objectValue else { throw ComponentAdapterError.denied }
        let required: Set<String> = ["workspaceID","installation","area","connection","revision","hostCapabilities"]
        let context = CJ.object(values.filter { required.contains($0.key) })
        switch input["action"] {
        case .string("googleDrivePickerStart"):
            guard Set(values.keys) == required.union(["action","port"]), let port = input["port"]?.intValue
            else { throw ComponentAdapterError.invalid }
            let picker = try GoogleDrivePicker(port:port)
            let account = try gateway.googleDriveAccount(context,device:device,state:state)
            guard account.entry == GoogleDrivePurpose.view.rawValue,
                  let installed = state.installed?[account.installation.uuidString], let generation = installed.generation,
                  GoogleDriveContract.trusted(installed,installation:account.installation),
                  try JSONEncoder().encode(context).count <= 65_536 else { throw ComponentAdapterError.denied }
            let secret = try HostAccountVault(host:service.host).read(account)
            guard secret.oauth?.client == picker.client, secret.oauth?.verifiedSubject == account.subject,
                  secret.refreshPending != true, !secret.expired || secret.refresh != nil,
                  try GoogleDriveOAuth.profile(GoogleDriveOAuth.reviewed).accepts(secret,for:account)
            else { throw ComponentAdapterError.denied }
            try gateway.registry.verifyContents(installed)
            let sessions = pending.values.filter { $0.store === service.store }
            guard sessions.count < 64, sessions.filter({ $0.device == device }).count < 8 else {
                throw ComponentAdapterError.conflict
            }
            let lease = try state.connectionLease(account.id)
            let id = UUID(), deadline = ContinuousClock.now + lifetime
            let url = try picker.authorization()
            let cleanup = Task.detached { [weak self] in
                do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                await self?.discard(id)
            }
            pending[id] = Pending(store:service.store,device:device,
                credentials:state.tokenOwners.filter { $0.value == device || $0.value == account.owner },
                context:context,account:account,generation:generation,lease:lease,
                picker:picker,deadline:deadline,cleanup:cleanup)
            return .object(["flow":.id(id),"authorization":.string(url.absoluteString)])
        case .string("googleDrivePickerFinish"), .string("googleDrivePickerCancel"):
            let cancel = input["action"] == .string("googleDrivePickerCancel")
            let expected = required.union(cancel ? ["action","flow"] : ["action","flow","response"])
            guard Set(values.keys) == expected, let id = input["flow"]?.uuid else { throw ComponentAdapterError.invalid }
            guard let ticket = pending[id] else {
                if cancel { return .object([:]) }
                throw ComponentAdapterError.denied
            }
            guard ticket.store === service.store, ticket.device == device, ticket.account.workspace == scope.workspace,
                  ticket.context == context
            else { throw ComponentAdapterError.denied }
            if cancel { discard(id); return .object([:]) }
            // Reserve before suspending. A replay must not cancel an active exchange.
            guard ticket.exchange == nil else { throw ComponentAdapterError.denied }
            defer { discard(id) }
            try ticket.validate(state,gateway:gateway)
            guard let installed = state.installed?[ticket.account.installation.uuidString],
                  let target = input["response"]?.stringValue else { throw ComponentAdapterError.denied }
            try gateway.registry.verifyContents(installed)
            let response = try ticket.picker.parse(target)
            if response == .denied { return .object(["denied":.bool(true)]) }
            let task = Task {
                do { return try await ticket.complete(response,gateway:gateway,service:service) }
                catch is GoogleDrivePicker.AccountMismatch {
                    // The user may need to remove an unintended grant at Google.
                    // Never send either account identity or file ID to the UI.
                    return CJ.object(["accountMismatch":.bool(true)])
                }
            }
            pending[id]?.exchange = task
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try ticket.validate(await service.store.snapshot(),gateway:gateway)
            guard pending[id] != nil else { throw ComponentAdapterError.denied }
            return result
        default: throw ComponentAdapterError.invalid
        }
    }
}
