import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// These commitments are deliberately independent of the attempt ID. An
    /// approval can survive handoff to a new attempt of this same frozen run.
    func actionStamp(_ request: ContextRequest) throws -> String {
        let chat = app.chats.first { $0.id == request.scope.chatID }
        return try TaskBasis.fingerprint([request.taskID.uuidString, request.deviceID.uuidString,
            TaskBasis.fingerprint(request.basis), chat?.approval?.version.uuidString ?? "",
            devices?.host?.uuidString ?? ""])
    }

    func revisions(_ binding: ComponentBinding) throws -> CJ {
        .object(try datasetRevisions(binding).mapValues(CJ.int))
    }

    func agentReceipts(_ task: UUID) -> [(UUID,CJ)] {
        components.receipts.compactMap { id, row in
            guard row["source"] == .string("agent"), row["task"]?.uuid == task else { return nil }
            if row["apple"] == .bool(true) { return (id,appleReview(row,id:id)) }
            if row["mail"] == .bool(true), let turn = context.mail[task], turn.active(task,in:self),
               turn.binding == row["binding"]?.uuid, var fields = row.objectValue {
                if row["status"] == .string("waiting"), let privateFields = turn.pending[id] {
                    fields.merge(privateFields) { _,new in new }
                }
                if row["status"] == .string("ok") { fields["evidence"] = turn.evidence[id] }
                return (id,.object(fields))
            }
            // A pending pre-upgrade task can still carry raw CLI evidence.
            // Keep the historical receipt unchanged and expose only status
            // on recovery, including to the local model and card projector.
            if row["evidence"]?["output"] != nil, row["evidence"]?["exitCode"] != nil,
               let key = row["binding"]?.uuid, let binding = bindings?.first(where: { $0.id == key }),
               let operations = installed?[binding.component]?.definition(binding)?["operations"]?.list,
               operations.contains(where: {
                   $0["id"] == row["operation"] && $0["execution"]?["adapter"] == .string("cli")
               }), var fields = row.objectValue {
                fields["evidence"] = row["evidence"]?["exitCode"] == .int(0) ? .object(["exitCode": .int(0)]) : nil
                return (id, .object(fields))
            }
            return (id,row)
        }.sorted { ($0.1["timestamp"]?.intValue ?? 0) < ($1.1["timestamp"]?.intValue ?? 0) }
    }
}

private extension RecordRestriction {
    // The same live operation is resolved at each policy check. The optional
    // host-side column is never forwarded as a component input.
    static func cloudList(_ request: ContextRequest, action: ComponentContextRead,
                          input: CJ, column: String? = nil) throws -> Self? {
        guard let basis = request.basis, basis.defaultTools, !basis.target.provider.isLocal,
              ReadConditions.list(action) else { return nil }
        guard basis.approvedCloud, basis.permitsAreaTool(action.binding.id),
              action.binding.eligible, !action.privateTurn, !request.steering.noLookup,
              ReadConditions(request).permits(action),
              let page = try? Self(action, input: input, column: column, local: false,
                                   permitsPaging: request.permitsListPaging)
        else { throw ComponentAdapterError.denied }
        return page
    }
}

extension Policy {
    func agentAction(_ request: ContextRequest, binding: ComponentBinding, payload: CJ,
                     id: UUID, in state: ServerState) throws -> CJ {
        let denied = ComponentAdapterError.denied
        guard let basis = request.basis, let package = state.installed?[binding.component],
              basis.epoch(for: binding) == state.componentEpoch(binding),
              basis.allows(binding, package: package), request.scope.areaID == binding.area,
              binding.projects.isEmpty || binding.projects.contains(where: { $0 == request.scope.projectID }),
              payload["binding"]?.uuid == binding.id, payload["requestDigest"]?.text == (try state.actionStamp(request)),
              let item = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                .first(where: { $0.id == payload["operation"]?.text }) else { throw denied }
        guard request.deviceTurn?.clarify != true else { throw denied }
        _ = try RecordRestriction.cloudList(request, action: item, input: payload["input"] ?? .null)
        if request.handoffDigest != nil || state.handoff(forTargetTask: request.taskID) != nil {
            try AreaHandoffExecution.check(request, binding: binding, payload: payload, id: id, in: state)
        } else if item.mutatingAction {
            try AreaHandoffProposal.checkLocalAction(request, in: state)
        }
        let execution = item.descriptor["execution"]
        if item.requiresOrdinaryStorageReview(request) {
            try item.checkStorageProposal(payload, id: id, request: request, in: state)
        }
        // resolve() calls this at request, approval, the host transport's
        // final check, and delivery. A private tool must never relay its
        // result through a different action, even on the same binding.
        let turn = state.context.mail[request.taskID]
        if let use = turn?.serviceUse {
            guard turn?.binding == binding.id, use.receipt == id, use.operation == item.descriptor,
                  turn?.active(request.taskID, in: state) == true else { throw denied }
        } else if item.managedUse {
            guard turn == nil, state.components.receipts[id] == nil, payload["readOnly"] == .bool(false),
                  let input = payload["input"] else { throw denied }
            _ = try ServiceModelUse(receipt: id, operation: item.descriptor, input: input,
                                    request: request, binding: binding, state: state)
        }
        if AppleHost.matches(execution) {
            guard let settings = state.components.settings[binding.id] else { throw denied }
            _ = try AppleHost.selection(item.descriptor, caller:"agent", binding:binding, settings:settings,
                                        state:state, cloud:!basis.target.provider.isLocal, target:request.deviceTurn?.target)
        } else if SystemSamplingHost.matches(execution) {
            guard let settings = state.components.settings[binding.id] else { throw denied }
            _ = try SystemSamplingHost.selection(settings, state:state, cloud:!basis.target.provider.isLocal,
                                                  target:request.deviceTurn?.target)
        } else if let target = request.deviceTurn?.target, target != request.deviceTurn?.host { throw denied }
        if execution?["adapter"] == .string("cli") {
            guard let path = state.components.directories[binding.id],
                  state.components.settings[binding.id]?["directoryID"]?.text ==
                    (try ComponentAdapterHost.directoryID(URL(fileURLWithPath: path))) else { throw denied }
        }
        if payload["revisions"] != (try state.revisions(binding)) {
            // Post-commit adapter checks see the new revision. Only permit
            // this operation's already durable, host-verified local receipt.
            guard let row = state.components.receipts[id], row["status"] == .string("ok"),
                  row["digest"]?.text == (try TaskBasis.fingerprint(payload)),
                  execution?["adapter"] == .string("storage"),
                  let execution, let data = try? state.grantedDataset(binding, execution: execution),
                  row["evidence"]?["revision"]?.intValue == data.revision else { throw ComponentAdapterError.conflict }
        }
        return item.descriptor
    }
}

extension ComponentInvocation {
    func agentDestination(_ op: CJ, state: ServerState, request: ContextRequest, fallback: String) throws -> String {
        guard let execution = op["execution"] else { throw ComponentAdapterError.invalid }
        var target = fallback
        if execution["adapter"] == .string("storage") {
            let dataset = try state.grantedDataset(binding, execution: execution)
            target = dataset.name + " · " + dataset.id.uuidString + " · " + (execution["collection"]?.text ?? "")
                + " · v" + String(dataset.revision)
            if let record = state.handoff(forTargetTask: request.taskID), record.proposal.action.calendar {
                let move = try CalendarHandoff(record, binding: binding, request: request, in: state)
                target += "\n" + move.preview
            }
        }
        if execution["adapter"] == .string("http") {
            var client = ComponentAdapterHost()
            let allowed = AppleSourceGrant.ordinaryResources(settings)
            let key = input["resource"]?.stringValue ?? (allowed.count == 1 ? allowed.first : nil)
            if let key { guard allowed.contains(key) else { throw ComponentAdapterError.denied } }
            else if op["resources"]?.list.isEmpty == false { throw ComponentAdapterError.denied }
            let legacy = try PackageContract.precedes(state.installed?[binding.component]?.manifest.minAidesVersion ?? "0.5.0", "0.8.0")
            client.resource = try BoundService.resolve(execution, selector: key, config: settings["configuration"] ?? .object([:]), legacy: legacy)
            target = try execution.field("method") + " " + client.endpoint(execution, input).absoluteString
            if let body = execution["body"]?.strings, !body.isEmpty { target += " · " + body.joined(separator: ", ") }
        }
        if execution["adapter"] == .string("javascript") {
            let operations = state.installed?[binding.component]?.definition(binding)?["operations"]?.list ?? []
            let available = state.installed?[binding.component].flatMap {
                GitHubInspection.split(op,binding:binding,package:$0) ? GitHubInspection.available(binding,in:state) : nil
            }
            target = operations.filter { operation in
                guard let name = operation["id"]?.stringValue else { return false }
                return execution["reads"]?.strings.contains(name) == true && available?.contains(name) != false
            }
                .compactMap { $0["execution"]?["url"]?.stringValue }.joined(separator: "\n")
        }
        let localDataset = LocalDatasetUse.applies(binding, in: state)
        if localDataset, execution["adapter"] == .string("javascript") {
            let ids = ServerState.datasetIDs(settings)
            target = ids.compactMap { state.components.datasets[$0] }.map {
                $0.name + " · " + $0.id.uuidString + " · v" + String($0.revision)
            }.sorted().joined(separator: "\n")
        }
        if localDataset || DataPurposePolicy.managed(execution), let basis = request.basis {
            let local = basis.target.provider.isLocal
            let chinese = request.componentLocale?.lowercased().hasPrefix("zh") == true
            let destination = local ? (chinese ? "本地" : "Local") : basis.target.provider.rawValue
            let notice = localDataset
                ? (chinese ? "\n仅本轮读取私密资料，交给 " : "\nOne-turn private records → ")
                : (chinese ? "\n本轮服务结果将发送至 " : "\nOne-turn service result → ")
            target += notice + destination + " · " + basis.target.identifier
            if let reviewer = basis.reviewer, !local {
                target += (chinese ? " · 本地审核 " : " · Local review ") + reviewer.identifier
            }
        }
        if DriveUse.matches(execution), let basis = request.basis {
            target += "\nOne-turn Google Drive access → Local · " + basis.target.identifier
            target += "\n" + (op["id"] == .string("find") ? "Up to five file titles and single-use references" :
                op["id"] == .string("extract") ? "Selected file excerpt" : "Selected file metadata")
        }
        if ContentUse.mail(execution), let basis = request.basis {
            let model = basis.target
            let destination = model.provider.isLocal ? "Local" : model.provider.rawValue
            target += "\nOne-turn mail access → " + destination + " · " + model.identifier
            if let connection = model.connection { target += " · " + String(connection.uuidString.prefix(8)) }
            if let reviewer = basis.reviewer, !model.provider.isLocal { target += " · Local review " + reviewer.identifier }
            target += "\n" + (op["id"] == .string("find") ? "Up to five senders, dates, subjects and references" :
                op["id"] == .string("extract") ? "Selected message excerpt" :
                op["id"] == .string("draft") ? "Status and one-turn draft reference" : "Status only")
        }
        let origin = state.devices?.profiles.first(where: { $0.id == device })?.alias ?? device.uuidString
        return origin + " → " + ProcessInfo.processInfo.hostName + "\n" + target
    }

    func executeAgent(approval: Bool = false) async throws -> CJ {
        let value = try await dispatch(approval: approval ? true : nil)
        if value["status"] == .string("waiting") { throw ApprovalWait() }
        guard value["status"] == .string("ok"), let data = value["data"] else { throw UnconfirmedEffect() }
        return data
    }
}

extension OperationGateway {
    func invokeAgent(store: StateStore<ServerState>, request: ContextRequest, binding: ComponentBinding,
                     operation: String, input: CJ, host: Host? = nil, delivery: ComponentDelivery = .init(),
                     requestKey: String? = nil, projecting expected: RecordRestriction? = nil,
                     proposed: Bool = false) async throws -> CJ {
        let state = await store.snapshot()
        let local = request.basis?.target.provider.isLocal == true
        let (_, catalog) = try runCatalog(for: request, in: state, local: local, checking: nil)
        let target = SourceLocation(binding.id, version: binding.version, position: operation)
        let item = try catalog.operation(target)
        try state.checkComponentSteering(request, operation: item.descriptor)
        guard catalog.unambiguous(item), let settings = state.components.settings[binding.id],
              let schema = item.descriptor["input"], let execution = item.descriptor["execution"],
              let values = input.objectValue else { throw ComponentAdapterError.denied }
        if item.mutatingAction && request.handoffDigest == nil {
            try AreaHandoffProposal.checkLocalAction(request, in: state)
        }
        try ComponentSchema.check(input, schema)
        let page = try RecordRestriction.cloudList(request, action: item, input: input,
                                                   column: expected?.requestedColumn)
        if let page, let expected {
            guard page == expected, let requestKey, page.cloudKey == requestKey else {
                throw ComponentAdapterError.denied
            }
        }
        let outbound = item.descriptor["effects"]?.strings.contains("outbound") == true
        if let turn = state.context.mail[request.taskID] {
            guard turn.active(request.taskID,in:state),
                  turn.permits(binding.id,operation:operation,input:input) else { throw ComponentAdapterError.denied }
        } else if DriveUse.matches(execution) {
            guard local, binding.entry == DriveUse.agent, DriveTurn().permits(operation,input:input,evidence:[:])
            else { throw ComponentAdapterError.denied }
        } else if ContentUse.mail(execution) {
            guard operation == "find" || (binding.entry == "gmailagent" &&
                execution["profile"]?["id"] == .string("gmailagent") && operation == "draft" &&
                (try? GmailMCPMail.proposal(input)) != nil) else { throw ComponentAdapterError.denied }
        }
        if LogHost.extract(execution) {
            try state.requirePairedDevice(request.deviceID)
            guard local, state.devices?.host != nil, let reference = input["reference"]?.stringValue,
                  !reference.isEmpty, let chat = state.app.chats.first(where: { $0.id == request.scope.chatID }),
                  chat.messages.contains(where: { $0.id == request.origin && $0.role == .user && $0.text.contains(reference) })
            else { throw ComponentAdapterError.denied }
        }
        let review = item.privateTurn || (item.mutatingAction && execution["proposes"] == nil) || (outbound && !values.isEmpty)
        if review {
            guard request.basis?.agentVersion == 1, request.projectWork == nil, requestKey != nil,
                  try JSONEncoder.sortedComponent(input).count <= 8192 else { throw ComponentAdapterError.denied }
        }
        let resources = AppleSourceGrant.ordinaryResources(settings)
        if !AppleHost.matches(execution), resources.count > 1, item.descriptor["resources"]?.list.isEmpty == false {
            guard let resource = values["resource"]?.stringValue, resources.contains(resource) else { throw ComponentAdapterError.denied }
        }
        if execution["adapter"] == .string("storage"), item.mutatingAction, review {
            let data = try state.grantedDataset(binding, execution: execution)
            guard data.manager?.uuidString == binding.component,
                  input["revision"]?.intValue == data.revision else { throw ComponentAdapterError.conflict }
        }
        let identity = try TaskBasis.fingerprint([request.taskID.uuidString, binding.id.uuidString, operation, TaskBasis.fingerprint(input)])
        let id = try Self.operationID(identity)
        var fields: [String: CJ] = ["area":.id(binding.area), "binding":.id(binding.id), "operation":.string(operation),
            "input":input, "readOnly":.bool(!review), "actionKey":.string(requestKey ?? identity),
            "revisions":try state.revisions(binding), "requestDigest":.string(try state.actionStamp(request))]
        if item.requiresOrdinaryStorageReview(request) {
            guard let attempt = request.attemptID else { throw ComponentAdapterError.denied }
            fields["proposalAttempt"] = .id(attempt)
            fields["proposalWorkspace"] = .id(request.scope.workspaceID)
            fields["proposalSequence"] = .int(request.steering.sequence)
        }
        let payload = CJ.object(fields)
        let call = ComponentInvocation(device: request.deviceID, source: .agent(request), binding: binding,
            payload: payload, settings: settings, id: id, store: store, gateway: self, host: host,
            areaEpoch: request.basis?.epoch(for: binding), delivery: delivery)
        let value = try await call.executeAgent()
        if let page {
            // A request key alone is not a projection. Only the matched
            // session page needs host row identity for continuation.
            return try AgentProjection.publicResult(page.project(value, keepingRowIDs: expected != nil))
        }
        if let target = execution["proposes"]?.stringValue {
            guard !proposed, let proposal = value["proposal"], proposal["operation"] == .string(target),
                  let args = proposal["input"], args.objectValue != nil else { throw ComponentAdapterError.invalid }
            return try await invokeAgent(store: store, request: request, binding: binding, operation: target,
                input: args, host: host, delivery: delivery, requestKey: requestKey, proposed: true)
        }
        return value
    }
}

extension ComponentDataset {
    /// A local mutation and the receipt share a transaction. Compare the
    /// resulting business fields with the approved values before publishing it.
    func verifyAgentChange(_ execution: CJ, input: CJ, result: CJ) throws {
        let conflict = ComponentAdapterError.conflict
        let rows = records[try execution.field("collection")] ?? []
        guard result["revision"]?.intValue == revision, result["changed"]?.intValue != nil else { throw conflict }
        if execution["action"]?.text == "delete" {
            guard let id = input["id"], !rows.contains(where: { $0["id"] == id }) else { throw conflict }
            return
        }
        var pending = [String:CJ]()
        for record in input["records"]?.list ?? [] {
            let id = try record.field("id")
            guard pending.updateValue(record, forKey: id) == nil else { throw conflict }
        }
        guard !pending.isEmpty else { throw conflict }
        for row in rows {
            guard let id = row["id"]?.stringValue, let expected = pending.removeValue(forKey: id) else { continue }
            guard let actual = row.objectValue, let desired = expected.objectValue,
                  actual.filter({ $0.key != "version" }) == desired.filter({ $0.key != "version" }) else { throw conflict }
        }
        guard pending.isEmpty else { throw conflict }
    }
}
