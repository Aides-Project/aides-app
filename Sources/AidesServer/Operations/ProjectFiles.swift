import AidesCore
import Darwin
import Foundation
import Vapor

struct FileIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let generation: UInt32

    fileprivate init(_ fd: Int32, directory: Bool) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || (info.st_nlink == 1 && info.st_size <= 16_384) else { throw ProjectIO.changed }
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
    }
}

struct ProjectGrant: Codable, Equatable, Sendable {
    let workspace: UUID
    let area: UUID
    let project: UUID
    let grantor: UUID
    let binding: CheckBinding
    let path: String
    let root: FileIdentity
    let script: FileIdentity
    let digest: String
    // Legacy grants originated at the selector on the host.
    var requester: UUID?

    func recheck() throws {
        try ProjectFiles.bound(self) { _, _ in }
    }

    func validateHost(in state: ServerState) throws {
        try state.requirePairedDevice(grantor)
        if requester != nil {
            try ResourceChoice.host(grantor, in: state)
        } else if let host = state.devices?.host, host != grantor { throw ProjectIO.changed }
    }
}

enum ProjectIO: Error { case changed, collision, uncertain, missing, unavailable }

/// All leaf operations are relative to a verified, open directory. The bytes
/// sent to the executor are the same snapshot whose digest was approved.
private enum ProjectFiles {
    static func withRoot<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
        guard path.hasPrefix("/"), path.utf8.count < 4096, !path.contains("\0"),
              path.split(separator: "/").count >= 2 else { throw ProjectIO.changed }
        return try ChatAttachmentFiles.withDirectory(in: URL(fileURLWithPath: path, isDirectory: true), operation: body)
    }

    static func read(_ name: String, at root: Int32) throws -> (Data, FileIdentity) {
        let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw errno == ENOENT ? ProjectIO.missing : ProjectIO.changed }
        defer { close(fd) }
        let before = try FileIdentity(fd, directory: false)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= 16_384 else { throw ProjectIO.changed }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard try FileIdentity(fd, directory: false) == before else { throw ProjectIO.changed }
        return (data, before)
    }

    static func script(at root: Int32) throws -> (Data, FileIdentity) {
        let (bytes, identity) = try read("check.sh", at: root)
        guard !bytes.isEmpty, !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else {
            throw ProjectIO.changed
        }
        return (bytes, identity)
    }

    static func bound<T>(_ grant: ProjectGrant, _ body: (Int32, Data) throws -> T) throws -> T {
        try withRoot(grant.path) { directory in
            guard try FileIdentity(directory, directory: true) == grant.root else { throw ProjectIO.changed }
            let (bytes, identity) = try script(at: directory)
            guard identity == grant.script, LocalImport.digest(bytes) == grant.digest else { throw ProjectIO.changed }
            return try body(directory, bytes)
        }
    }
}

extension OperationGateway {
    func projectChoice(_ choice: ResourceChoice, at path: String) throws -> ProjectGrant {
        let project = try choice.request.identifier("project")
        guard let platform = ProjectPlatform(rawValue: try choice.request.field("platform")),
              let reports = choice.request["canReport"]?.boolValue else { throw Abort(.badRequest) }
        return try ProjectFiles.withRoot(path) { root in
            let (script, identity) = try ProjectFiles.script(at: root)
            return try ProjectGrant(workspace: choice.workspace, area: choice.area, project: project,
                grantor: choice.target, binding: .init(id: UUID(), platform: platform, canReport: reports),
                path: path, root: FileIdentity(root, directory: true), script: identity,
                digest: LocalImport.digest(script), requester: choice.requester)
        }
    }

    /// Legacy same-device picker handoff. A remote choice uses a separate,
    /// in-memory ticket and cannot consume this staging file.
    func folder(ticket: UUID, project: UUID, device: UUID, state: ServerState) throws -> (ProjectGrant, UUID?) {
        let scope = try policy.page(device, in: state)
        let file = registry.workspace.appending(path: "ProjectChoices").appending(path: ticket.uuidString)
        let choice = try AppJSON.decoder().decode(ProjectFolderChoice.self, from: LocalImport.read(file, limit: 8192))
        guard choice.project == project, choice.device == device,
              state.devices?.host == nil || state.devices?.host == device,
              (0...120).contains(Date.now.timeIntervalSince(choice.createdAt)),
              state.app.projects.contains(where: { $0.id == project && $0.areaID == choice.area }) else {
            throw Abort(.forbidden)
        }
        try FileManager.default.removeItem(at: file)
        try state.requireArea(choice.area)
        let grant = try observed("project.bind", scope: scope, target: project, key: ticket.uuidString) {
            try ProjectFiles.withRoot(choice.path) { root in
                let (script, identity) = try ProjectFiles.script(at: root)
                return try ProjectGrant(workspace: scope.workspace, area: choice.area, project: project,
                    grantor: device, binding: .init(id: UUID(), platform: choice.platform, canReport: choice.canReport),
                    path: choice.path, root: FileIdentity(root, directory: true), script: identity,
                    digest: LocalImport.digest(script))
            }
        }
        return (grant, choice.previous)
    }
}

/// Only this file can mint a short-lived executor capability. Every launch
/// also rechecks the matching durable dispatch and the live claim.
struct OperationPermit: Sendable {
    fileprivate let owner: AttemptToken
    fileprivate let operation: UUID
    fileprivate let fingerprint: String
    fileprivate let environment: OperationEnvironment
    fileprivate let digest: String
    fileprivate let until: ContinuousClock.Instant

    func check(process: Data, linux: Bool) throws {
        guard ContinuousClock.now < until, environment == (linux ? .linuxVM : .seatbelt),
              LocalImport.digest(process) == digest else { throw ProjectIO.changed }
    }
}

struct ProjectProposal: Sendable {
    let scope: OperationScope
    let binding: ProjectGrant
    let target: String
    let payload: Data
    let record: OperationEntry
    let rule: OperationRule
    fileprivate init(scope: OperationScope, binding: ProjectGrant, target: String, payload: Data,
                     record: OperationEntry, rule: OperationRule) {
        self.scope = scope
        self.binding = binding
        self.target = target
        self.payload = payload
        self.record = record
        self.rule = rule
    }

    var id: UUID { record.operation.id }
    var fingerprint: String { record.fingerprint }
}

extension OperationGateway {
    /// Resolve all parameters from the frozen plan and earlier receipts. No
    /// arbitrary command, path or report content is accepted from the planner.
    func proposal(_ op: PlannedOperation, pin: ContextRequest, book: OperationBook, state: ServerState,
                  checkingApproval: UUID? = nil) throws -> ProjectProposal {
        let scope: OperationScope
        if let device = checkingApproval {
            _ = try policy.page(device, in: state)
            guard let task = state.runs.first(where: { $0.id == pin.taskID && $0.status == .waiting }),
                  let model = state.app.models.first(where: { $0.id == pin.modelID }) else { throw ObsoleteAttempt() }
            try state.validateRequest(task, model: model)
            scope = OperationScope(workspace: pin.scope.workspaceID, device: device, area: pin.scope.areaID,
                project: pin.scope.projectID, chat: pin.scope.chatID, run: task.id, origin: pin.origin, attempt: pin.attemptID)
        } else {
            scope = try policy.scope(for: pin, in: state)
        }
        let binding = try policy.current(pin, in: state)
        guard let plan = pin.projectWork, let attempt = pin.attemptID, book.run == pin.taskID,
              book.seal == (try TaskBasis.fingerprint(plan)), plan.operations.indices.contains(book.completed),
              plan.operations[book.completed] == op else { throw ProjectIO.changed }
        let rule = policy.rule(op, plan: plan, binding: binding.binding)
        guard rule != .blocked else { throw ProjectIO.unavailable }
        let target = try op.target(in: plan)
        let data = try observed("project.prepare", scope: scope, target: plan.project, key: op.id.uuidString) {
            try ProjectFiles.bound(binding) { directory, script -> Data in
                switch op.action {
                case .inspect, .validate: return script
                case .createReport, .verifyReport:
                    if op.action == .createReport, book.current?.status != .dispatched && book.current?.status != .unknown {
                        var info = stat()
                        guard fstatat(directory, target, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                            throw ProjectIO.collision
                        }
                    }
                    return try Self.report(plan: plan, book: book, script: binding.digest)
                }
            }
        }
        let digest = LocalImport.digest(data)
        let key = try TaskBasis.fingerprint([pin.scope.workspaceID.uuidString, pin.scope.chatID.uuidString,
            pin.taskID.uuidString, pin.origin.uuidString, pin.deviceID.uuidString, book.seal, op.id.uuidString,
            op.action.rawValue, target, op.environment.rawValue, digest, "project-check", "offline"])
        let entry = OperationEntry(operation: op, fingerprint: key, payloadDigest: digest, payloadBytes: data.count,
                                   status: .dispatched, reason: "dispatched", attempt: attempt)
        return ProjectProposal(scope: scope, binding: binding, target: target, payload: data, record: entry, rule: rule)
    }

    static func report(plan: ProjectAuthority, book: OperationBook, script: String) throws -> Data {
        guard let result = book.entries.first(where: { $0.operation.action == .validate && $0.status == .verified }),
              let code = result.exitCode, let output = result.outputDigest, let count = result.outputBytes,
              let creation = plan.operations.first(where: { $0.action == .createReport }) else { throw CheckpointError() }
        // Output is untrusted. Report only observed facts, never shell output or paths.
        return Data("""
        # Project check

        Result \(code == 0 ? "PASS" : "FAIL")
        Exit status \(code)
        Script SHA-256 \(script)
        Captured output \(count) bytes
        Output SHA-256 \(output)
        Operation \(creation.id.uuidString)

        """.utf8)
    }

    func validateProject(_ proposal: ProjectProposal, claim: ClaimedReply, model: ModelProfile,
                         in state: ServerState, files: Bool = true) throws {
        try claim.validate(in: state, model: model)
        guard let pin = state.context.requests[claim.run.id],
              try policy.scope(for: pin, in: state) == proposal.scope,
              try policy.current(pin, in: state) == proposal.binding,
              let plan = pin.projectWork, plan.operations.contains(proposal.record.operation)
        else { throw ProjectIO.changed }
        if files { try ProjectFiles.bound(proposal.binding) { _, _ in } }
    }

    func executeProject(_ proposal: ProjectProposal, claim: ClaimedReply, model: ModelProfile,
                        store: StateStore<ServerState>, manager: SandboxManager,
                        dispatched: OperationEntry) async throws -> OperationEntry {
        let op = proposal.record.operation
        guard dispatched.status == .dispatched, dispatched.fingerprint == proposal.fingerprint,
              dispatched.payloadDigest == proposal.record.payloadDigest, proposal.rule != .blocked,
              dispatched.attempt == claim.owner.attemptID, dispatched.operation == op else { throw ObsoleteAttempt() }
        if proposal.rule == .human || (proposal.rule == .localReview && op.action != .createReport) {
            guard dispatched.approver != nil, let expiry = dispatched.expires, expiry > .now else { throw ProjectIO.changed }
        }
        let validate: @Sendable () async throws -> Void = {
            let state = await store.snapshot()
            try validateProject(proposal, claim: claim, model: model, in: state)
            guard let live = try await store.operationBook(claim).current,
                  live.status == .dispatched, live.fingerprint == proposal.fingerprint, live.attempt == dispatched.attempt,
                  live.approver.map({ actor in state.app.devices.contains { $0.id == actor } }) ?? true,
                  live.expires.map({ $0 > .now }) ?? true
            else { throw ObsoleteAttempt() }
        }
        try await validate()
        let permit = OperationPermit(owner: claim.owner, operation: op.id, fingerprint: proposal.fingerprint,
                                     environment: op.environment, digest: dispatched.payloadDigest, until: .now + .seconds(12))
        var result = dispatched
        if op.action == .validate {
            let cache = await store.snapshot().context.commandOutputs
            let program: CommandDisplay.Program = op.environment == .linuxVM ? .linuxCheck : .macCheck
            let started = ContinuousClock.now
            let value: SandboxResult
            do {
                value = try await manager.run(proposal.payload, linux: op.environment == .linuxVM,
                                              permit: permit, beforeLaunch: {
                    try await store.snapshot().checkSteering(claim.run.id, before: op.action)
                }, validate: validate)
            } catch {
                let outcome: CommandDisplay.Outcome
                switch error {
                case SandboxError.timedOut: outcome = .timedOut
                case SandboxError.exceededLimit: outcome = .limit
                case is CancellationError: outcome = .cancelled
                default: outcome = .unavailable
                }
                cache.record(task: claim.run.id, operation: op.id, fingerprint: proposal.fingerprint,
                             program: program, started: started, outcome: outcome, attemptID: dispatched.attempt)
                throw error
            }
            // A projection is inert until the matching receipt commits.
            cache.record(task: claim.run.id, operation: op.id, fingerprint: proposal.fingerprint,
                         program: program, started: started, outcome: .exited,
                         code: value.exitCode, output: value.output, standardError: value.standardError,
                         attemptID: dispatched.attempt)
            result.exitCode = value.exitCode
            result.outputBytes = value.output.count + (value.standardError?.count ?? 0)
            result.outputDigest = CommandOutputCache.digest(value.output, standardError: value.standardError)
        } else {
            result.artifact = try await store.performNative(proposal, permit: permit, claim: claim, model: model,
                                                            gateway: self)
        }
        try await validate()
        result.finish(.verified, reason: "verified")
        return result
    }

    /// A lost create receipt can be recovered only from the exact artifact,
    /// including the embedded operation ID. A missing artifact proves nothing.
    func reconcile(_ proposal: ProjectProposal, prior: OperationEntry) throws -> OperationEntry {
        guard prior.operation.action == .createReport, prior.fingerprint == proposal.fingerprint,
              prior.status == .dispatched || prior.status == .unknown else { throw ProjectIO.uncertain }
        return try ProjectFiles.bound(proposal.binding) { directory, _ in
            let (bytes, identity) = try ProjectFiles.read(proposal.target, at: directory)
            guard bytes == proposal.payload else { throw ProjectIO.uncertain }
            var result = prior
            result.attempt = proposal.record.attempt
            result.artifact = identity
            result.finish(.verified, reason: "verified")
            return result
        }
    }
}

private extension StateStore where State == ServerState {
    /// Serialize the final authorization check and bounded native file access
    /// with revocation. No SQLite transaction is held during the file operation.
    func performNative(_ proposal: ProjectProposal, permit: OperationPermit, claim: ClaimedReply, model: ModelProfile,
                       gateway: OperationGateway) throws -> FileIdentity {
        try gateway.validateProject(proposal, claim: claim, model: model, in: snapshot(), files: false)
        try snapshot().checkSteering(claim.run.id, before: proposal.record.operation.action)
        let book = try operationBook(claim)
        guard let current = book.current, current.status == .dispatched,
              permit.environment == .native, permit.owner == claim.owner, permit.until > .now,
              permit.operation == proposal.id, permit.fingerprint == current.fingerprint,
              permit.digest == LocalImport.digest(proposal.payload) else { throw ProjectIO.changed }
        if let actor = current.approver {
            try snapshot().requirePairedDevice(actor)
            guard let expires = current.expires, expires > .now else { throw ProjectIO.changed }
        }
        return try ProjectFiles.bound(proposal.binding) { directory, _ in
            try Task.checkCancellation()
            let op = current.operation
            if op.action == .inspect { return proposal.binding.script }
            guard ProjectAuthority.validName(proposal.target), proposal.binding.binding.canReport,
                  op.action == .createReport || op.action == .verifyReport else { throw ProjectIO.changed }
            let expected: FileIdentity
            if op.action == .createReport {
                let fd = openat(directory, proposal.target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw ProjectIO.collision }
                defer { close(fd) }
                expected = try FileIdentity(fd, directory: false)
                let count = proposal.payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                guard count == proposal.payload.count, fsync(fd) == 0 else { throw ProjectIO.uncertain }
            } else {
                guard let created = book.entries.first(where: { $0.operation.action == .createReport }),
                      created.status == .verified, let artifact = created.artifact else { throw CheckpointError() }
                expected = artifact
            }
            let (actual, identity) = try ProjectFiles.read(proposal.target, at: directory)
            guard actual == proposal.payload, expected == identity else { throw ProjectIO.uncertain }
            return identity
        }
    }
}
