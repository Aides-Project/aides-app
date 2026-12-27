import AidesCore
import Foundation
import Synchronization

/// The only running-tool channel to an enrolled resource Mac. The user
/// message, model request, attempt token and workspace paths stay on the host.
struct RemoteProjectTool: Sendable {
    let gateway: OperationGateway
    let store: StateStore<ServerState>
    let claim: ClaimedReply
    let model: ModelProfile?
    let grant: ProjectEditGrant
    let intent: ProjectEditIntent

    private func validate(_ state: ServerState) throws {
        let scope = try gateway.toolScope(claim, model, state)
        guard grant.remoteSelection != nil, scope.grant == grant, scope.intent == intent else { throw ProjectIO.changed }
    }

    private func send<Value: Decodable>(_ command: RemoteDiskCommand) async throws -> Value {
        let bytes = try await gateway.sendRemoteEdit(grant: grant, device: intent.device, store: store,
                                                     payload: AppJSON.encoder().encode(command)) { state, item, seal in
            try validate(state)
            // Listing, reading, preparing, and checking a prior operation
            // can never request even a single write permit.
            guard item == nil, seal == nil else { throw ProjectIO.changed }
        }
        return try AppJSON.decoder().decode(Value.self, from: bytes)
    }

    func list(_ directory: String) async throws -> [String] {
        guard intent.needsDiscovery, model?.kind.isLocal == true,
              directory.isEmpty || (intent.includes(directory + "/") && grant.binding.access.recursive &&
                                     grant.binding.access.includes(directory)) else { throw ProjectIO.changed }
        let names: [String] = try await send(.list(intent, directory))
        let prefix = directory.isEmpty ? "" : directory + "/"
        guard names.count <= 10_000 else { throw ProjectIO.changed }
        return try names.filter { name in
            guard intent.includes(name) else { return false }
            let file = name.hasSuffix("/") ? String(name.dropLast()) : name
            guard file.utf8.starts(with: prefix.utf8), !file.dropFirst(prefix.count).contains("/"),
                  grant.binding.access.includes(file) else { throw ProjectIO.changed }
            return true
        }
    }

    func read(_ path: String, vacant: Bool, reference: String) async throws -> ProjectToolOffer.File {
        guard (model != nil || vacant), intent.includes(path), grant.binding.access.includes(path),
              ProjectEditRiskPolicy.target(path) != .blocked else { throw ProjectIO.changed }
        let file: RemoteDiskFile = try await send(.read(intent, path, vacant))
        guard file.path.utf8.elementsEqual(path.utf8), vacant == (file.original == nil),
              file.original.map({ ProjectEditRiskPolicy.content($0) != .blocked }) ?? true else { throw ProjectIO.changed }
        let target = ProjectToolTarget.remote(try ProjectRelativePath(path), grant: grant, seal: file.seal, original: file.original)
        try target.validate(grant: grant)
        return .init(reference: reference, target: target, original: file.original, forceReview: file.forceReview ?? true)
    }
}

extension RemoteProjectTool {
    /// Only a newly prepared proposal can reach .apply. On restart, a pending
    /// journal entry requires manual review even if it had been routine.
    func perform(_ commands: [ProjectToolEdit]?, step: Int = 0) async throws -> ProjectEditPlan? {
        try claim.run.weeklySave?.verify(commands, step: step)
        let response: RemoteDiskPlan
        let batch: RemoteProjectToolBatch?
        if let commands {
            batch = try RemoteProjectToolBatch(commands, grant: grant, intent: intent, step: step)
            let edits = try commands.map { command -> RemoteDiskEdit in
                func seal(_ target: ProjectToolTarget) throws -> String {
                    guard case .remote(_, _, let value, _) = target else { throw ProjectIO.changed }
                    return value
                }
                return try .init(input: command.input, source: seal(command.source),
                                 destination: command.destination.map(seal),
                                 forceReview: command.forceReview ? true : nil)
            }
            let legacy = step == 0 && !commands.contains(where: \.forceReview)
            response = try await send(legacy ? .prepare(intent, edits) : .prepareStep(intent, step, edits))
        } else {
            batch = nil
            response = try await send(step == 0 ? .status(intent) : .statusStep(intent, step))
            if response.plan == nil {
                guard !response.automatic, !response.decided, response.results == nil else { throw ProjectIO.changed }
                return nil
            }
        }
        let plan = try checked(response, step: step)
        try batch?.verifyPrior(response.prior ?? [], step: step, automatic: response.automatic)
        try batch?.verify(plan.items)
        if response.automatic {
            guard let batch, batch.routine, !response.decided else { throw ProjectIO.changed }
            let result = try await apply(plan)
            let final = try checked(result, step: step)
            guard result.decided, !result.automatic, result.prior == response.prior,
                  final.fingerprint == plan.fingerprint else { throw ProjectIO.uncertain }
            try batch.verify(final.items)
            return try await finish(result, plan: final)
        }
        return try await finish(response, plan: plan)
    }

    private func checked(_ response: RemoteDiskPlan, step: Int) throws -> ProjectEditPlan {
        guard let plan = response.plan, let results = response.results,
              plan.id == (try ProjectToolEdit.operation(run: claim.run.id, step: step)), plan.run == intent.task,
              plan.project == grant.project, plan.device == grant.grantor, plan.undoOf == nil,
              plan.fingerprint.utf8.count == 64, plan.fingerprint.allSatisfy(\.isHexDigit),
              results.run == plan.run, results.chat == intent.chat, results.area == grant.area,
              results.project == grant.project, results.binding == intent.revision,
              results.target == grant.grantor, results.revision > 0,
              plan.items.isEmpty || ProjectEditBudget.classify(plan.items) != .blocked,
              plan.sequence == (response.decided && !plan.items.isEmpty ? 2 : 1)
        else { throw ProjectIO.changed }
        try claim.run.weeklySave?.verify(plan.items)
        for item in plan.items {
            guard item.before == nil, item.after == nil,
                  intent.matchesDirectory(path: item.name, levels: item.directoryPaths),
                  intent.directoryPath == nil || (!response.automatic && plan.items.count == 1 &&
                      results.files.contains(where: { $0.id == item.id && $0.directoryPaths == item.directoryPaths })),
                  intent.allows(item.kind, path: item.name, destination: item.destination),
                  grant.binding.access.allows(item.kind, path: item.name, destination: item.destination),
                  item.id == (try OperationGateway.operationID(TaskBasis.fingerprint([plan.id.uuidString, item.name]))),
                  (item.status == .pending) == !response.decided else { throw ProjectIO.changed }
        }
        if !response.decided {
            guard !plan.items.isEmpty, plan.expires > .now,
                  let review = results.reviews.first(where: { $0.id == plan.id }),
                  review.action == .apply, review.sequence == plan.sequence, review.expires == plan.expires,
                  review.fingerprint == plan.fingerprint, review.selected == plan.items.map(\.id)
            else { throw ProjectIO.changed }
        }
        return plan
    }

    private func apply(_ plan: ProjectEditPlan) async throws -> RemoteDiskPlan {
        let payload = try AppJSON.encoder().encode(RemoteDiskCommand.apply(intent, plan.fingerprint))
        let issued = Mutex(Set<UUID>())
        let data = try await gateway.sendRemoteEdit(grant: grant, device: intent.device, store: store,
                                                    payload: payload) { state, item, seal in
            try validate(state)
            if item != nil || seal != nil {
                guard let item, seal == plan.fingerprint, plan.expires > .now,
                      plan.items.contains(where: { $0.id == item }),
                      issued.withLock({ $0.insert(item).inserted }) else { throw ProjectIO.changed }
            }
        }
        let result = try AppJSON.decoder().decode(RemoteDiskPlan.self, from: data)
        let permitted = issued.withLock { $0 }
        guard let saved = result.plan, saved.items.allSatisfy({ $0.status != .verified || permitted.contains($0.id) })
        else { throw ProjectIO.uncertain }
        return result
    }

    private func finish(_ response: RemoteDiskPlan, plan: ProjectEditPlan) async throws -> ProjectEditPlan {
        guard let results = response.results else { throw ProjectIO.changed }
        try await store.recordRemoteEdits(results, grant: grant, device: intent.device)
        if !response.decided {
            try await store.update { state in
                try validate(state)
                guard plan.expires > .now else { throw ProjectIO.changed }
                try state.stopReply(claim, status: .waiting, reason: "projectEditApproval")
                state.context.requests[claim.run.id]?.editWaitID = plan.id
            }
            throw ApprovalWait()
        }
        try validate(await store.snapshot())
        return plan
    }
}
