import AidesCore
import Foundation

/// A rename is a single, same-directory move. The durable review commits
/// only to the signed locator and the accepted name digest. A list ticket
/// from either chat can never be submitted as a replacement.
struct FileHandoff: Sendable {
    private let record: AreaHandoffRecord
    private let request: ContextRequest
    private let binding: ComponentBinding
    private let settings: CJ
    private let root: ComponentFilePin
    private let target: UUID
    private let resource: String
    private let name: String
    private let listing: CJ
    private let preview: CJ
    private let move: CJ
    private let id: UUID
    private let payload: CJ

    private init(_ record: AreaHandoffRecord, request: ContextRequest, in state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        let source = record.proposal.source
        let grant = try WorkspaceFileGrant.resolve(source, in: state)
        let binding = grant.binding
        guard case .rename = record.proposal.action, grant.provider == .host, grant.account == nil,
              let basis = request.basis, basis.target.provider.isLocal, basis.agentVersion == 1,
              let digest = request.handoffDigest, digest == (try record.digest()),
              request.taskID == record.targetTaskID, request.deviceID == record.deviceID,
              request.deviceTurn?.target == grant.target, request.deviceTurn?.host == grant.target,
              request.deviceTurn?.clarify == false,
              let origin = state.context.requests[record.sourceTaskID],
              origin.deviceTurn?.target == nil || origin.deviceTurn?.target == grant.target,
              let package = state.installed?[binding.component], basis.allows(binding, package: package),
              basis.componentEpoch == state.components.areaEpochs?[binding.area],
              let settings = state.components.settings[binding.id],
              let input = try HostFileSelection.grants(settings)["source"],
              let output = try HostFileSelection.grants(settings)["output"],
              input.actions.isSuperset(of: ["list","move"]), input.pin.name == nil,
              output.pin.name == nil, output.pin.identity == input.pin.identity,
              output.pin.root.path.utf8.elementsEqual(input.pin.root.path.utf8),
              output.actions == ["create"], output.metric == nil,
              output.binding == binding.id, output.target == grant.target, output.area == binding.area,
              output.installation == binding.component, output.entry == binding.entry,
              output.resource == input.resource else { throw denied }
        let actions = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
        let list = try grant.agentListing(in: state)
        guard actions.contains(where: { $0.descriptor == list }), list["effects"]?.strings == ["read"],
              list["connection"] == nil else { throw denied }
        func operation(_ action: String, profile: String?, effect: String) throws -> CJ {
            let matches = actions.filter { item in
                guard let execution = item.fileExecution else { return false }
                return execution["capability"] == .string("file") && execution["action"] == .string(action)
                    && execution["profile"]?["id"]?.stringValue == profile && item.descriptor["connection"] == nil
                    && item.descriptor["effects"]?.strings == [effect]
                    && item.descriptor["resources"]?.strings == [input.resource]
            }
            guard matches.count == 1, let op = matches.first else { throw denied }
            return op.descriptor
        }
        let move = try operation("move", profile: nil, effect: "update")
        let destination = try record.proposal.renameDestination(in: state)
        try ComponentFilePin.validate(destination)
        self.record = record
        self.request = request
        self.binding = binding
        self.settings = settings
        self.target = grant.target
        self.root = input.pin
        self.resource = input.resource
        self.name = destination
        self.listing = list
        self.preview = try operation("read", profile: "plan", effect: "read")
        self.move = move
        self.id = try OperationGateway.operationID(TaskBasis.fingerprint(["rename", digest]))
        // Deliberately no input. The generic component dispatcher must never
        // accept this commitment as an executable move.
        self.payload = .object(["area": .id(binding.area), "binding": .id(binding.id),
            "operation": .string(try move.field("id")), "actionKey": .string(digest), "readOnly": .bool(false),
            "revisions": try state.revisions(binding), "requestDigest": .string(try state.actionStamp(request))])
    }

    /// Invoked by the normal agent review policy, including a decision on
    /// another paired client. An altered ID, name, scope or payload is stale.
    static func check(_ record: AreaHandoffRecord, request: ContextRequest, binding: ComponentBinding,
                      payload: CJ, id: UUID, in state: ServerState) throws {
        let expected = try Self(record, request: request, in: state)
        guard id == expected.id, payload == expected.payload, binding.id == expected.binding.id,
              binding.generation == expected.binding.generation, binding.version == expected.binding.version
        else { throw ComponentAdapterError.denied }
        let receipts = state.agentReceipts(request.taskID)
        if receipts.isEmpty {
            guard record.receipt == nil, state.components.receipts[id] == nil else { throw ComponentAdapterError.denied }
            return
        }
        guard receipts.count == 1, let (key, row) = receipts.first, key == id, record.receipt == id,
              row["digest"] == .string(try TaskBasis.fingerprint(payload)), row["payload"] == payload,
              row["binding"]?.uuid == binding.id, row["operation"] == expected.move["id"],
              row["generation"]?.uuid == binding.generation, row["version"]?.intValue == binding.version,
              row["executionDevice"]?.uuid == expected.target, row["device"]?.uuid == record.deviceID,
              ["waiting","dispatching"].contains(row["status"]?.text),
              let stamp = row["timestamp"]?.intValue, (0..<300).contains(Date().timeIntervalSince1970 - Double(stamp))
        else { throw ComponentAdapterError.denied }
    }

    /// Visible only through authenticated inspection of this waiting task.
    /// No raw paths, private arguments or handles in the stored receipt.
    static func review(_ record: AreaHandoffRecord, row: CJ, in state: ServerState) throws -> CJ {
        guard let pin = state.context.fileHandoffPreviews[record.targetTaskID], let old = pin.name,
              try DocumentWorkspaceAdapter.matchesHostFile(record.proposal.source, pin: pin),
              var fields = row.objectValue, let operation = row["operation"] else { throw ComponentAdapterError.denied }
        let name = try record.proposal.renameDestination(in: state)
        try pin.withParent { try FileSaveDisk.vacant(name, in: $0) }
        let label = old.debugDescription + " → " + name.debugDescription
        fields["summary"] = .string(label)
        fields["review"] = .object(["operation": operation, "effects": .array([.string("update")]),
            "target": .string(label), "account": .string(""), "resources": .array([]), "arguments": .string("")])
        return .object(fields)
    }

    private func invocation(_ execution: AreaHandoffExecution, input: CJ? = nil) -> ComponentInvocation {
        ComponentInvocation(device: request.deviceID, source: .agent(request), binding: binding,
            payload: input.map { .object(["input": $0]) } ?? payload, settings: settings, id: id,
            store: execution.store, gateway: execution.operations, host: execution.gateway.host,
            areaEpoch: request.basis?.componentEpoch)
    }

    private func validate(_ execution: AreaHandoffExecution, in state: ServerState) throws {
        try Task.checkCancellation()
        _ = try execution.operations.policy.scope(for: request, in: state)
        let current = try state.checkedHandoff(for: execution.claim)
        guard current.id == record.id, state.components.settings[binding.id] == settings,
              try execution.operations.policy.agentAction(request, binding: binding, payload: payload, id: id,
                                                          in: state) == move else { throw ComponentAdapterError.denied }
    }

    /// No service, script, path or model dispatch. Validate the actual operation
    /// contract and installed bytes even for the native preflight helpers.
    private func hostRequest(_ execution: AreaHandoffExecution, op: CJ, input: CJ) async throws -> HostRequest {
        let state = await execution.store.snapshot()
        try validate(execution, in: state)
        guard let adapter = op["execution"], let package = state.installed?[binding.component],
              let entry = package.manifest.connectors?.first(where: { $0.id == binding.entry }),
              execution.operations.registry.workspace == execution.gateway.host.directory
        else { throw ComponentAdapterError.denied }
        _ = try ComponentRead.entry(package, path: "component.json", registry: execution.operations.registry)
        _ = try ComponentRead.entry(package, path: entry.entry, registry: execution.operations.registry)
        let call = invocation(execution, input: input)
        let stamp = try call.hostGrant(op, in: state)
        return HostRequest(input: input, operation: op, execution: adapter, settings: settings,
            action: try adapter.field("action"), capability: "file", caller: "agent",
            profile: adapter["profile"]?["id"]?.stringValue, binding: binding, device: request.deviceID, id: id,
            target: target, directory: nil, host: execution.gateway.host, store: execution.store, selector: resource,
            localModel: true, conditional: nil, check: {
                let live = await execution.store.snapshot()
                try validate(execution, in: live)
                guard try call.hostGrant(op, in: live) == stamp else { throw ComponentAdapterError.denied }
            }, credential: { throw ComponentAdapterError.denied })
    }

    private func prepare(_ execution: AreaHandoffExecution) async throws -> ComponentFilePin {
        var offset = 0
        // Same bounded listing as WorkspaceOriginals. Each page owns fresh
        // capabilities, including the directory. Release all of them here.
        for _ in 0..<4 {
            let input = try ResolvedFileLocation.hostListing(schema: listing["input"], resource: resource, offset: offset)
            let list = try await hostRequest(execution, op: listing, input: input)
            let output = try await FileHost.execute(list)
            let tokens = (output["items"]?.list.compactMap { $0["handle"]?.stringValue } ?? [])
                + [output["directory"]?.stringValue].compactMap { $0 }
            let hit: ComponentFilePin?
            do {
                hit = try await match(execution, list: list, output: output)
            } catch {
                for token in tokens { await HostFileVault.shared.revoke(token) }
                throw error
            }
            for token in tokens { await HostFileVault.shared.revoke(token) }
            if let hit { return hit }
            guard output["more"] == .bool(true), let next = output["offset"]?.intValue,
                  next > offset else { break }
            offset = next
        }
        throw ComponentAdapterError.conflict
    }

    private func match(_ execution: AreaHandoffExecution, list: HostRequest, output: CJ) async throws -> ComponentFilePin? {
        let scope = try await HostFiles.scope(list)
        guard let items = output["items"]?.arrayValue, let directory = output["directory"],
              let planAdapter = preview["execution"], let moveAdapter = move["execution"],
              let listSchema = listing["output"] else { throw ComponentAdapterError.invalid }
        try ComponentSchema.check(output, listSchema)
        for row in items {
            try Task.checkCancellation()
            let file = try await HostFileVault.shared.resolve(row.field("handle"), scope: scope, action: "move")
            guard case .external(let pin) = file.source, pin.root == root.root, pin.identity == root.identity,
                  try DocumentWorkspaceAdapter.matchesHostFile(record.proposal.source, pin: pin) else { continue }
            let state = await execution.store.snapshot()
            guard let old = pin.name, old == row["name"]?.stringValue, CloudBoundary.classify(old) != .credential,
                  let source = state.context.requests[record.sourceTaskID]
            else { throw ComponentAdapterError.denied }
            let intent = try state.workspaceHandoffIntent(source)
            guard intent.deictic ? source.selection?.workspaceSources == [record.proposal.source]
                    : old.caseInsensitiveCompare(intent.query) == .orderedSame else { throw ComponentAdapterError.denied }
            let context = FilePlanning.Scope(binding: binding.id, version: binding.version, resource: resource)
            var planning = FilePlanning()
            let page = try planning.project(.object(["items": .array([row]), "directory": directory]),
                input: list.input, scope: context, execution: list.execution)
            guard let handle = page.planning["items"]?.list.first?["handle"], let folder = page.planning["directory"]
            else { throw ComponentAdapterError.invalid }
            let item = CJ.object(["handle": handle, "directory": folder, "name": .string(name)])
            let input = try planning.resolve(.object(["action": .string("move"), "items": .array([item])]),
                                              scope: context, execution: planAdapter)
            let preflight = try await hostRequest(execution, op: preview, input: input)
            let result = try await FileHost.execute(preflight)
            guard let schema = preview["output"] else { throw ComponentAdapterError.invalid }
            try ComponentSchema.check(result, schema)
            let ready = try planning.project(result, input: input, scope: context, execution: planAdapter)
            guard let proposed = ready.planning["proposals"], !ready.partial else { throw ComponentAdapterError.conflict }
            let args = try planning.resolve(.object(["items": proposed]), scope: context, execution: moveAdapter)
            let change = try await hostRequest(execution, op: move, input: args)
            let plan = try await FileSavePlan.make(change)
            guard plan.steps.count == 1, let step = plan.steps.first, step.action == "move",
                  step.source == pin, step.pin.identity == root.identity,
                  step.pin.root.path.utf8.elementsEqual(root.root.path.utf8), step.name.utf8.elementsEqual(name.utf8),
                  let schema = move["output"] else { throw ComponentAdapterError.denied }
            try ComponentSchema.check(.object(["receipt": .id(id), "items": .array([.object([
                "index": .int(0), "name": .string(name), "status": .string("ok")])])]), schema)
            return pin
        }
        return nil
    }

    static func execute(_ execution: AreaHandoffExecution, record: AreaHandoffRecord,
                        request: ContextRequest) async throws -> UUID {
        let state = await execution.store.snapshot()
        let receipts = state.agentReceipts(request.taskID)
        if receipts.contains(where: { ["dispatching","unknown"].contains($0.1["status"]?.text) }) {
            throw UnconfirmedEffect()
        }
        let change = try Self(record, request: request, in: state)
        let original = try await change.prepare(execution)
        if receipts.isEmpty {
            try await change.pause(execution, original: original)
            throw ApprovalWait()
        }
        try await change.commit(execution, original: original)
        return change.id
    }

    private func pause(_ execution: AreaHandoffExecution, original: ComponentFilePin) async throws {
        try await execution.store.update { state in
            try validate(execution, in: state)
            let index = try execution.claim.index(in: state)
            guard state.agentReceipts(request.taskID).isEmpty, state.runs[index].hadComponentReview != true,
                  state.components.receipts[id] == nil,
                  var row = try invocation(execution).receipt("waiting").objectValue
            else { throw ComponentAdapterError.denied }
            try original.withParent { try FileSaveDisk.vacant(name, in: $0) }
            row["executionDevice"] = .id(target)
            row["attempt"] = .id(execution.claim.owner.attemptID)
            row["operationID"] = .id(id)
            state.context.fileHandoffPreviews[request.taskID] = original
            state.runs[index].hadComponentReview = true
            try state.stopReply(execution.claim, status: .waiting, reason: "componentApproval")
            try state.updateHandoff(for: request.taskID, status: .awaitingApproval, receipt: id)
            state.components.receipts[id] = .object(row)
        }
    }

    private func approved(_ execution: AreaHandoffExecution, original: ComponentFilePin,
                          status: String, in state: ServerState) throws -> [String:CJ] {
        try validate(execution, in: state)
        guard execution.claim.run.hadComponentReview == true, record.receipt == id,
              let fields = state.components.receipts[id]?.objectValue, fields["status"] == .string(status),
              fields["approved"] == .bool(true), let approver = fields["approver"]?.uuid,
              fields["operationID"]?.uuid == id,
              let stamp = fields["timestamp"]?.intValue, let decision = fields["decisionTime"]?.intValue,
              Double(decision) / 1000 >= Double(stamp), Double(decision) / 1000 <= Date().timeIntervalSince1970,
              try DocumentWorkspaceAdapter.matchesHostFile(record.proposal.source, pin: original)
        else { throw ComponentAdapterError.denied }
        try state.requirePairedDevice(approver)
        return fields
    }

    private func commit(_ execution: AreaHandoffExecution, original: ComponentFilePin) async throws {
        // A durable dispatch boundary prevents replay even if the process dies
        // after rename but before the terminal database commit.
        try await execution.store.update { state in
            var fields = try approved(execution, original: original, status: "waiting", in: state)
            try original.withParent { try FileSaveDisk.vacant(name, in: $0) }
            fields["status"] = .string("dispatching")
            state.components.receipts[id] = .object(fields)
            try state.updateHandoff(for: request.taskID, status: .processing, receipt: id)
            state.revise()
        }
        let completed = try await execution.store.update { state -> Bool in
            do {
                _ = try approved(execution, original: original, status: "dispatching", in: state)
                // Recheck the pin, use RENAME_EXCL and verify the inode + sync
                // while the store serializes revocation and cancellation.
                try root.withParent { try FileSaveDisk.move(original, to: $0, name: name) }
            } catch ComponentAdapterError.unknown {
                throw UnconfirmedEffect()
            } catch {
                state.recordOutcome(try invocation(execution).receipt("failed"), id: id)
                return false
            }
            state.recordOutcome(try invocation(execution).receipt("ok"), id: id)
            try state.completeAreaHandoff(request, receipt: id)
            state.revise()
            return true
        }
        guard completed else { throw ComponentAdapterError.conflict }
    }
}
