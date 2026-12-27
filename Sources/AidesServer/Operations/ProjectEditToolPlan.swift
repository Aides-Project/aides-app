import AidesCore
import Darwin
import Foundation

/// A proposal from running tools has no client-selected tickets and never
/// examines a reply. All targets must still match the ones actually read.
struct ProjectEditToolPlan {
    let grant: ProjectEditGrant
    let intent: ProjectEditIntent
    let run: Run

    private func localPlan() throws -> ProjectEditLocalPlan {
        guard run.id == intent.task, run.inputMessageID == intent.origin, run.chatID == intent.chat
        else { throw ProjectIO.changed }
        return ProjectEditLocalPlan(grant: grant, intent: intent)
    }

    func fingerprint(_ commands: [ProjectToolEdit]) throws -> String {
        try localPlan().fingerprint(commands)
    }

    func prepare(_ commands: [ProjectToolEdit], operation: UUID,
                 history: [ProjectEditBatch], step: Int = 0) throws -> (batch: ProjectEditBatch, rule: OperationRule) {
        try localPlan().prepare(commands, operation: operation, history: history, step: step)
    }
}

/// Both the host and a paired resource Mac plan against their own verified
/// local references. Only the host needs the full Run and model context.
struct ProjectEditLocalPlan {
    let grant: ProjectEditGrant
    let intent: ProjectEditIntent

    /// The live attempt is checked separately on every entry. A replacement
    /// attempt still refers to this exact user request and candidate set.
    func fingerprint(_ commands: [ProjectToolEdit]) throws -> String {
        guard (1...ProjectEditBudget.hardItems).contains(commands.count) else { throw ProjectIO.changed }
        var inputs = [String]()
        var size = 0
        for command in commands {
            let input = command.input
            size += input.text?.utf8.count ?? 0
            guard !input.model, (input.text?.utf8.count ?? 0) <= ProjectEditBudget.hardFileBytes,
                  size <= ProjectEditBudget.hardTotalBytes else { throw ProjectIO.changed }
            inputs.append(try TaskBasis.fingerprint([
                input.kind.rawValue, input.name, TaskBasis.fingerprint(input.destination),
                TaskBasis.fingerprint(input.text), TaskBasis.fingerprint(command.source.local),
                TaskBasis.fingerprint(command.destination?.local)
            ] + (command.forceReview ? ["review"] : [])))
        }
        return try TaskBasis.fingerprint([
            "project.tool.1", intent.task.uuidString, intent.origin.uuidString, TaskBasis.fingerprint(intent),
            TaskBasis.fingerprint(inputs)
        ])
    }

    func prepare(_ commands: [ProjectToolEdit], operation: UUID,
                 history: [ProjectEditBatch], step: Int = 0) throws -> (batch: ProjectEditBatch, rule: OperationRule) {
        let seal = try fingerprint(commands)
        let names = commands.flatMap { [$0.input.name, $0.input.destination].compactMap { $0 } }
        guard (step == 0 ? intent.covers(names) : intent.directoryPath == nil), Set(try names.map { try ProjectRelativePath($0).key }).count == names.count,
              names.allSatisfy({ ProjectEditRiskPolicy.target($0) != .blocked }) else { throw ProjectIO.changed }
        let dependency = try step == 0 ? nil : ProjectEditStepDependency(step, grant: grant, intent: intent, history: history)
        let prior = dependency?.prior ?? history.filter { $0.plan.run == intent.task && $0.action == .apply }
            .sorted { $0.revision < $1.revision }.flatMap { $0.plan.items }
        var targets = [UUID: ProjectEditTarget]()
        var destinations = [UUID: ProjectEditTarget]()
        var items = [ProjectEditItem]()
        var cost = 0
        var executable = false
        for command in commands {
            try Task.checkCancellation()
            let input = command.input
            guard let source = command.source.local else { throw ProjectIO.changed }
            let destination = try command.destination.map { target in
                guard let local = target.local else { throw ProjectIO.changed }
                return local
            }
            let directory = source.directoryPaths
            let writes = directory == nil && (input.kind == .create || input.kind == .modify)
            guard intent.matchesDirectory(path: input.name, levels: directory),
                  intent.allows(input.kind, path: input.name, destination: input.destination),
                  grant.binding.access.allows(input.kind, path: input.name, destination: input.destination),
                  input.name.utf8.elementsEqual(source.path.value.utf8),
                  input.destination.map({ Data($0.utf8) }) == destination.map({ Data($0.path.value.utf8) }),
                  destination?.pin == nil, (source.pin == nil) == (input.kind == .create),
                  writes == (input.text != nil) else { throw ProjectIO.changed }
            try dependency?.validate(source, kind: input.kind)
            try source.validate(grant: grant)
            try destination?.validate(grant: grant)
            let before: String?
            if source.pin != nil {
                let baseline = try ProjectEditTarget.read(grant: grant, path: input.name)
                guard baseline.target == source else { throw ProjectIO.changed }
                before = baseline.text
            } else {
                before = nil
            }
            let after = input.kind == .move ? before : input.text
            if input.kind == .modify, let before, let after, before.utf8.elementsEqual(after.utf8) { continue }
            cost += (before?.utf8.count ?? 0) + (after?.utf8.count ?? 0)
            guard cost <= ProjectEditBudget.hardTotalBytes else { throw ProjectIO.changed }
            for target in [source, destination].compactMap({ $0 }) {
                if target.directoryIDs == nil, try target.requiresExecutableReview(grant) { executable = true }
            }
            let key = try TaskBasis.fingerprint([operation.uuidString, input.name])
            let id = try OperationGateway.operationID(key)
            let item = ProjectEditItem(id: id, kind: input.kind, name: input.name, destination: input.destination,
                before: before, after: after, beforeDigest: source.digest,
                afterDigest: after.map { LocalImport.digest(Data($0.utf8)) },
                beforeBytes: before?.utf8.count ?? 0, afterBytes: after?.utf8.count ?? 0, status: .pending,
                directoryPaths: directory)
            items.append(item)
            targets[id] = source
            destinations[id] = destination
        }
        var rule: OperationRule = .routine
        if !items.isEmpty {
            var risk = ProjectEditRiskPolicy.risk(items, prior: prior)
            if risk == .ordinary && (intent.directoryPath != nil || intent.requiresReview || executable ||
                commands.contains(where: \.forceReview)) { risk = .review }
            rule = try Policy().editRule(grant: grant, setting: intent.setting, items: items, prior: prior, risk: risk)
            guard rule == .routine || rule == .human else { throw ProjectIO.changed }
        }

        let expiry = Date.now.addingTimeInterval(OperationLimits.approvalLifetime)
        let plan = ProjectEditPlan(id: operation, run: intent.task, project: grant.project, device: grant.grantor,
            undoOf: nil, expires: expiry, recoveryExpires: expiry, sequence: 1, fingerprint: "", items: items)
        let batch = try ProjectEditBatch(plan: plan, grant: grant, chat: intent.chat, origin: intent.origin,
            requester: intent.device, policy: intent.setting?.version, intent: seal,
            targets: targets, destinations: destinations)
        try batch.rejectUnresolvedOverlap(history)
        return (batch, rule)
    }
}

extension ProjectEditTarget {
    func requiresExecutableReview(_ grant: ProjectEditGrant) throws -> Bool {
        try withParent(grant: grant) { parent, leaf in
            guard faccessat(parent, ".", W_OK | X_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
                throw ProjectIO.changed
            }
            guard let pin else { return false }
            let stat = try FileSaveDisk.pinnedInfo(parent, pin)
            guard faccessat(parent, leaf, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0,
                  stat.st_mode & 0o6000 == 0 else { throw ProjectIO.changed }
            return stat.st_mode & 0o111 != 0
        }
    }
}

extension ProjectEditBatch {
    /// A lost receipt is not permission to replace another writer's output.
    func rejectUnresolvedOverlap(_ history: [ProjectEditBatch]) throws {
        let keys = Set(targets.values.map(\.path.key) + destinations.values.map(\.path.key))
        let directoryRoots = try targets.values.compactMap { target in
            try target.directoryPaths?.first.map { try ProjectRelativePath($0).key }
        }
        for other in history where other.grant.root.identity == grant.root.identity && other.plan.id != plan.id {
            for item in other.plan.items where item.status == .unknown || item.status == .dispatched {
                for path in [item.name, item.destination].compactMap({ $0 }) {
                    let key = try ProjectRelativePath(path).key
                    guard !keys.contains(key), !directoryRoots.contains(where: { key == $0 || key.hasPrefix($0 + "/") })
                    else { throw ProjectIO.uncertain }
                }
                if let first = item.directoryPaths?.first {
                    let root = try ProjectRelativePath(first).key
                    guard !keys.contains(where: { $0 == root || $0.hasPrefix(root + "/") })
                    else { throw ProjectIO.uncertain }
                }
            }
        }
    }
}
