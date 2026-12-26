import AidesCore
import Foundation

/// The source is only a signed locator. Never forward its query, provider
/// references or message text. Both approvals belong to the target MailTurn.
enum MailHandoff {
    private static let find = CJ.object(["unread": .bool(true)])

    static func authorize(_ record: AreaHandoffRecord, request: ContextRequest,
                          in state: ServerState) throws -> ComponentBinding {
        let source = record.proposal.source
        guard case .markRead = record.proposal.action, ExternalWorkspaceAdapter.isMail(source),
              record.targetTaskID == request.taskID, request.handoffDigest == (try record.digest()),
              request.scope.areaID == source.area, request.scope.projectID == source.project,
              let id = source.binding, let account = source.account, source.device == (try HostAccount.custodian(in: state)),
              let basis = request.basis, basis.target.provider.isLocal, basis.selectedConnectors == [id],
              state.components.settings[id]?["connection"]?.uuid == account else { throw ComponentAdapterError.denied }
        let binding = try state.activeBinding(id)
        guard binding.kind == .connector, binding.generation == source.generation, binding.area == record.targetAreaID,
              ["fastmail", "outlook", "icloud", "imap"].contains(binding.entry),
              let package = state.installed?[binding.component], basis.allows(binding, package: package),
              basis.componentEpoch == state.components.areaEpochs?[binding.area] else { throw ComponentAdapterError.denied }
        // Check both rights before asking to disclose even a list of senders.
        let actions = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
        for (operation, action) in [("find", "read"), ("change", "update")] {
            guard let op = actions.first(where: { $0.id == operation })?.descriptor,
                  op["connection"] == .string(binding.entry), op["effects"]?.strings == [action, "outbound"],
                  let route = op["execution"], route["adapter"] == .string("host"), route["version"] == .int(1),
                  route["capability"] == .string("service"), route["action"] == .string(action),
                  route["profile"]?["id"] == .string(binding.entry), route["proposes"] == nil
            else { throw ComponentAdapterError.denied }
        }
        return binding
    }

    private static func change(_ record: AreaHandoffRecord, request: ContextRequest,
                               in state: ServerState) throws -> CJ {
        let row = try ExternalWorkspaceAdapter.matchingMail(record.proposal.source, request: request, in: state)
        return try .object(["id": .string(row.field("id")), "version": .string(row.field("version")),
                            "change": .string("read")])
    }

    private static func key(_ task: UUID, _ binding: UUID,
                            _ operation: String, _ input: CJ) throws -> UUID {
        try OperationGateway.operationID(TaskBasis.fingerprint([task.uuidString, binding.uuidString,
                                                               operation, TaskBasis.fingerprint(input)]))
    }

    static func lookupID(task: UUID, binding: UUID) throws -> UUID {
        try key(task, binding, "find", find)
    }

    /// Called before review, on approval, and again inside dispatch and the
    /// host's checks. Only one bounded search and one exact change may exist.
    static func check(_ record: AreaHandoffRecord, request: ContextRequest, binding: ComponentBinding,
                      payload: CJ, id: UUID, in state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        guard try authorize(record, request: request, in: state).id == binding.id,
              payload["area"]?.uuid == binding.area, payload["binding"]?.uuid == binding.id,
              payload["readOnly"] == .bool(false), payload["actionKey"]?.stringValue == request.handoffDigest,
              let operation = payload["operation"]?.stringValue, let input = payload["input"],
              try key(request.taskID, binding.id, operation, input) == id else { throw denied }
        let rows = state.agentReceipts(request.taskID)
        let turn = state.context.mail[request.taskID]
        let findID = try lookupID(task: request.taskID, binding: binding.id)
        switch operation {
        case "find":
            guard input == find, rows.allSatisfy({ $0.0 == findID }) else { throw denied }
        case "change":
            guard let (_, prior) = rows.first(where: { $0.0 == findID }),
                  prior["status"] == .string("ok"), prior["operation"] == .string("find"),
                  prior["binding"]?.uuid == binding.id, prior["generation"]?.uuid == binding.generation,
                  prior["mail"] == .bool(true), prior["device"]?.uuid == request.deviceID,
                  let approver = prior["approver"]?.uuid,
                  ["ok", "partial"].contains(prior["evidence"]?["status"]?.text),
                  rows.allSatisfy({ $0.0 == findID || $0.0 == id }),
                  try change(record, request: request, in: state) == input,
                  turn?.permits(binding.id, operation: operation, input: input) == true else { throw denied }
            try state.requirePairedDevice(approver)
        default: throw denied
        }
        guard let (_, current) = rows.first(where: { $0.0 == id }) else {
            guard record.receipt == (operation == "find" ? nil : findID),
                  operation != "find" || turn == nil else { throw denied }
            return
        }
        guard record.receipt == id, current["operation"] == .string(operation),
              current["device"]?.uuid == request.deviceID, current["generation"]?.uuid == binding.generation,
              current["mail"] == .bool(true), current["binding"]?.uuid == binding.id,
              current["digest"]?.text == (try TaskBasis.fingerprint(payload)),
              let turn, turn.active(request.taskID, in: state), turn.binding == binding.id else { throw denied }
        switch current["status"]?.text {
        case "waiting", "dispatching":
            guard turn.pending[id]?["payload"] == payload, let time = current["timestamp"]?.intValue,
                  Date().timeIntervalSince1970 < Double(time) + 300 else { throw denied }
        case "ok": // ComponentInvocation rechecks immediately after recording the private result.
            guard turn.evidence[id] != nil else { throw denied }
        default: throw denied
        }
    }

    static func execute(_ execution: AreaHandoffExecution, record: AreaHandoffRecord,
                        request: ContextRequest) async throws -> UUID {
        let state = await execution.store.snapshot()
        let active = try state.checkedHandoff(for: execution.claim)
        let binding = try authorize(active, request: request, in: state)
        guard active.id == record.id, let digest = request.handoffDigest,
              let settings = state.components.settings[binding.id] else { throw ComponentAdapterError.denied }
        let rows = state.agentReceipts(request.taskID)
        if rows.isEmpty {
            guard execution.claim.run.hadComponentReview != true, active.receipt == nil else {
                throw ComponentAdapterError.denied
            }
            _ = try await execution.operations.invokeAgent(store: execution.store, request: request, binding: binding,
                operation: "find", input: find, host: execution.gateway.host, delivery: execution.delivery, requestKey: digest)
            throw ComponentAdapterError.denied // A new private operation must suspend for review.
        }
        if rows.contains(where: { ["dispatching", "unknown"].contains($0.1["status"]?.text) }) {
            throw UnconfirmedEffect()
        }
        guard execution.claim.run.hadComponentReview == true, let id = active.receipt,
              let (_, row) = rows.first(where: { $0.0 == id }), row["status"] == .string("waiting"),
              row["approved"] == .bool(true), let approver = row["approver"]?.uuid,
              let payload = row["payload"] else { throw ComponentAdapterError.denied }
        try state.requirePairedDevice(approver)
        try check(active, request: request, binding: binding, payload: payload, id: id, in: state)
        let call = ComponentInvocation(device: request.deviceID, source: .agent(request), binding: binding,
            payload: payload, settings: settings, id: id, store: execution.store, gateway: execution.operations,
            host: execution.gateway.host, areaEpoch: request.basis?.componentEpoch, delivery: execution.delivery)
        let result = try await call.executeAgent(approval: true)
        let latest = await execution.store.snapshot()
        guard latest.components.receipts[id]?["status"] == .string("ok"),
              latest.context.mail[request.taskID]?.evidence[id] == result else { throw UnconfirmedEffect() }
        if row["operation"] == .string("find") {
            let current = try latest.checkedHandoff(for: execution.claim)
            let input = try change(current, request: request, in: latest)
            _ = try await execution.operations.invokeAgent(store: execution.store, request: request, binding: binding,
                operation: "change", input: input, host: execution.gateway.host, delivery: execution.delivery, requestKey: digest)
            throw ComponentAdapterError.denied
        }
        // An adapter can successfully return a refusal or rate limit. Only a
        // provider-verified mutation is a completion receipt for the handoff.
        guard row["operation"] == .string("change"), result["status"] == .string("verified") else {
            throw ComponentAdapterError.failed
        }
        return id
    }
}
