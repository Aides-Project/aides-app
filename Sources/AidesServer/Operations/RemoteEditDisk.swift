import AidesCore
import Darwin
import Foundation

/// One invocation per accepted job. The desktop owns the native bookmark
/// and the authenticated workspace session. Neither one is stored here.
struct RemoteEditDisk {
    let job: RemoteEditJob
    let grant: ProjectEditGrant
    let directory: URL
    let gateway: OperationGateway
    private let storage: ComponentFilePin

    init(_ request: RemoteEditDiskRequest) throws {
        job = request.job
        directory = request.directory
        guard job.workspace == request.workspace, job.selection == request.selection,
              job.project == request.project, job.area == request.area, job.binding.target == request.target,
              request.access.permits(job.binding.access),
              directory.lastPathComponent == request.target.uuidString,
              directory.deletingLastPathComponent().lastPathComponent == request.workspace.uuidString
        else { throw ProjectIO.changed }
        storage = try ComponentFilePin.choose(directory, directory: true)
        gateway = OperationGateway(registry: ComponentRegistry(workspace: directory))
        // The target holds the grant. Per-run and per-decision requesters
        // are bound independently in each batch, including third-device reviews.
        grant = ProjectEditGrant(workspace: request.workspace, area: request.area, project: request.project,
                                 grantor: request.target, requester: request.target, root: request.root,
                                 binding: job.binding)
        try validateRoot()
    }

    private func validateRoot() throws {
        try storage.withParent { fd in
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
            else { throw ProjectIO.changed }
        }
        try grant.validateLocalRoot(workspace: directory)
    }

    func perform() throws -> Data {
        let command = try AppJSON.decoder().decode(RemoteDiskCommand.self, from: job.payload)
        switch command {
        case let .recall(scope):
            // Keep lookbacks outside the recovery, purge and dispatch path.
            let result = try scope.recalledEdits(grant: grant, directory: directory)
            return try AppJSON.encoder().encode(result)
        case let .list(intent, directory):
            try validate(intent)
            guard intent.needsDiscovery, directory.isEmpty || intent.includes(directory + "/") else {
                throw ProjectIO.changed
            }
            let entries = try ProjectEditTarget.list(grant: grant, directory: directory).filter(intent.includes)
            return try AppJSON.encoder().encode(entries)
        case let .read(intent, path, vacant):
            try validate(intent)
            let file = try resolve(intent, path: path, vacant: vacant)
            return try AppJSON.encoder().encode(file.file)
        default:
            let result = try ProjectEditJournal.access(directory: directory, workspace: job.workspace,
                                                        create: true) { journal -> Data in
                try validateRoot()
                try journal.purgeExpired(using: gateway)
                let batches = try history(journal)
                switch command {
                case let .history(command):
                    return try performHistory(command, journal: journal, batches: batches)
                case let .prepare(intent, edits):
                    return try process(intent, edits: edits, journal: journal, batches: batches)
                case let .status(intent):
                    return try process(intent, journal: journal, batches: batches)
                case let .prepareStep(intent, step, edits):
                    return try process(intent, step: step, edits: edits, journal: journal, batches: batches)
                case let .statusStep(intent, step):
                    return try process(intent, step: step, journal: journal, batches: batches)
                case let .apply(intent, seal):
                    guard let plan = batches.first(where: { $0.plan.fingerprint == seal })?.plan,
                          let step = try ProjectToolEdit.step(run: intent.task, operation: plan.id)
                    else { throw ProjectIO.changed }
                    return try process(intent, step: step, seal: seal, journal: journal, batches: batches)
                case .list, .read, .recall:
                    throw ProjectIO.changed
                }
            }
            guard let result else { throw ProjectIO.changed }
            return result
        }
    }

    /// Reading under an exclusive journal lease reconciles a previous
    /// process's durable dispatch. It never acquires a fresh write permit.
    func history(_ journal: ProjectEditJournal) throws -> [ProjectEditBatch] {
        var batches = try journal.batches(project: grant.project).filter { $0.grant == grant }
        for index in batches.indices {
            try gateway.reconcileLocalBatch(&batches[index], journal: journal) {
                $0.grant == grant && (try? validateRoot()) != nil
            }
        }
        return batches.sorted { $0.revision < $1.revision }
    }

    private func validate(_ intent: ProjectEditIntent, review: Bool = false) throws {
        guard intent.version == ProjectEditProtocol.version, intent.workspace == grant.workspace,
              intent.project == grant.project, intent.area == grant.area, intent.target == grant.grantor,
              intent.revision == grant.binding.revision, review || intent.device == job.requester,
              grant.binding.access.mode != .readOnly else { throw ProjectIO.changed }
    }

    private func resolve(_ intent: ProjectEditIntent, path: String, vacant: Bool) throws
        -> (file: RemoteDiskFile, target: ProjectEditTarget) {
        let shouldBeEmpty = intent.allows(.create, path: path) ||
            intent.paths.contains { intent.allows(.move, path: $0, destination: path) }
        guard vacant == shouldBeEmpty, intent.includes(path), grant.binding.access.includes(path),
              ProjectEditRiskPolicy.target(path) != .blocked else { throw ProjectIO.changed }
        let target: ProjectEditTarget
        let original: String?
        if vacant {
            target = try intent.directoryPath == nil ? ProjectEditTarget.vacant(grant: grant, path: path)
                : ProjectEditTarget.directoryVacancy(grant: grant, path: path)
            original = nil
        } else {
            let snapshot = try ProjectEditTarget.read(grant: grant, path: path)
            guard ProjectEditRiskPolicy.content(snapshot.text) != .blocked else { throw ProjectIO.changed }
            target = snapshot.target
            original = snapshot.text
        }
        let seal = try TaskBasis.fingerprint([
            job.selection.uuidString, TaskBasis.fingerprint(intent), TaskBasis.fingerprint(target)
        ])
        let review = try target.directoryIDs != nil || target.requiresExecutableReview(grant)
        return (RemoteDiskFile(path: path, seal: seal, original: original, forceReview: review), target)
    }

    private func command(_ edit: RemoteDiskEdit, intent: ProjectEditIntent) throws -> ProjectToolEdit {
        let input = edit.input
        guard intent.allows(input.kind, path: input.name, destination: input.destination),
              grant.binding.access.allows(input.kind, path: input.name, destination: input.destination)
        else { throw ProjectIO.changed }
        let source = try resolve(intent, path: input.name, vacant: input.kind == .create)
        let destination = try input.destination.map { try resolve(intent, path: $0, vacant: true) }
        guard edit.source == source.file.seal, edit.destination == destination?.file.seal
        else { throw ProjectIO.changed }
        return ProjectToolEdit(input: input, source: source.target, destination: destination?.target,
                               forceReview: edit.forceReview == true)
    }

    private func validate(_ batch: ProjectEditBatch, intent: ProjectEditIntent) throws {
        guard batch.grant == grant, batch.action == .apply, batch.plan.run == intent.task,
              try ProjectToolEdit.step(run: intent.task, operation: batch.plan.id) != nil,
              batch.chat == intent.chat, batch.origin == intent.origin, batch.requester == intent.device,
              batch.policy == intent.setting?.version, batch.remoteAdmission?.selection == job.selection,
              batch.remoteAdmission?.intent == (try TaskBasis.fingerprint(intent)),
              batch.plan.items.allSatisfy({
                  intent.matchesDirectory(path: $0.name, levels: $0.directoryPaths) &&
                      intent.allows($0.kind, path: $0.name, destination: $0.destination)
              })
        else { throw ProjectIO.changed }
    }

    private func process(_ intent: ProjectEditIntent, step: Int = 0, edits: [RemoteDiskEdit]? = nil, seal: String? = nil,
                         journal: ProjectEditJournal, batches: [ProjectEditBatch]) throws -> Data {
        try validate(intent)
        let operation = try ProjectToolEdit.operation(run: intent.task, step: step)
        let inputs = try edits.map(RemoteDiskEdit.fingerprint)
        var automatic = false
        var known = batches
        if var batch = batches.first(where: { $0.plan.id == operation }) {
            try validate(batch, intent: intent)
            if let inputs, inputs != batch.remoteAdmission?.inputs { throw ProjectIO.changed }
            if let seal {
                guard batch.plan.fingerprint == seal, batch.remoteAdmission?.routine == true else {
                    throw ProjectIO.changed
                }
                if batch.selected == nil {
                    try apply(&batch, intent: intent, decision: nil, journal: journal)
                    known = try history(journal)
                }
            }
        } else if let edits, let inputs {
            guard step > 0 || !batches.contains(where: { $0.plan.run == intent.task }) else { throw ProjectIO.changed }
            let commands = try edits.map { try command($0, intent: intent) }
            let planner = ProjectEditLocalPlan(grant: grant, intent: intent)
            let proposal = try planner.prepare(commands, operation: operation,
                                               history: journal.batches(project: grant.project), step: step)
            var batch = proposal.batch
            automatic = proposal.rule == .routine && !batch.plan.items.isEmpty
            try batch.bindRemote(.init(selection: job.selection, intent: TaskBasis.fingerprint(intent),
                                       inputs: inputs, routine: automatic))
            try journal.saveBatch(&batch)
            known.append(batch)
        } else if seal != nil {
            throw ProjectIO.changed
        }
        let batch = known.first { $0.plan.id == operation }
        let results = try batch.map { _ in try summary(intent, batches: known, journal: journal) }
        var prior = [ProjectEditBatch]()
        if batch != nil {
            for index in 0..<step {
                let id = try ProjectToolEdit.operation(run: intent.task, step: index)
                guard let record = known.first(where: { $0.plan.id == id }) else { throw ProjectIO.changed }
                try validate(record, intent: intent)
                prior.append(record)
            }
        }
        return try AppJSON.encoder().encode(RemoteDiskPlan(batch: batch, results: results,
                                                          automatic: automatic, prior: prior))
    }

    func decide(_ batch: inout ProjectEditBatch, intent: ProjectEditIntent, decision: ProjectEditDecision,
                journal: ProjectEditJournal) throws {
        try validate(intent, review: true)
        try validate(batch, intent: intent)
        if let prior = batch.decision {
            guard prior == decision, batch.approver == job.requester else { throw ProjectIO.changed }
            return
        }
        try apply(&batch, intent: intent, decision: decision, journal: journal)
    }

    private func apply(_ batch: inout ProjectEditBatch, intent: ProjectEditIntent,
                       decision: ProjectEditDecision?, journal: ProjectEditJournal) throws {
        if decision?.selected.isEmpty != true {
            let all = try journal.batches(project: grant.project)
            try batch.rejectUnresolvedOverlap(all)
            let prior = try ProjectEditStepDependency.recheck(batch, intent: intent, history: all)
            let items = batch.plan.items
            let risk = ProjectEditRiskPolicy.risk(items, prior: prior)
            let rule = try gateway.policy.editRule(grant: grant, setting: intent.setting,
                                                   items: items, prior: prior, risk: risk)
            guard rule != .blocked, decision != nil ||
                    (batch.remoteAdmission?.routine == true && !intent.requiresReview && rule == .routine)
            else { throw ProjectIO.changed }
        }
        try execute(&batch, decision: decision, journal: journal) {
            try validate(intent, review: decision != nil)
        }
    }

    func execute(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?,
                 journal: ProjectEditJournal, validate: () throws -> Void) throws {
        try gateway.executeLocalBatch(&batch, decision: decision, device: job.requester, journal: journal,
                                      validate: validate, check: { current, _ in
            try validateRoot()
            guard current.grant == grant, current.plan.expires > .now,
                  journal.workspace == grant.workspace, current.plan.device == grant.grantor,
                  current.plan.project == grant.project,
                  (current.approver ?? current.requester) == job.requester else { throw ProjectIO.changed }
            return OperationScope(workspace: grant.workspace, device: job.requester, area: grant.area,
                                  project: grant.project, chat: current.chat, run: current.plan.run,
                                  origin: current.origin)
        }, permit: { item, fingerprint in
            try RemoteEditDiskPipe.permit(job: job.id, item: item, fingerprint: fingerprint)
        })
    }
}
