import AidesCore
import Foundation

/// An offer retains either a verified local file or the selected device's
/// opaque version. Only the resource device can resolve a remote version.
/// Neither choice is serializable as a model reference.
enum ProjectToolTarget: Sendable {
    case host(ProjectEditTarget)
    case remote(ProjectRelativePath, grant: ProjectEditGrant, seal: String, original: String?)

    var local: ProjectEditTarget? {
        if case .host(let target) = self { return target }
        return nil
    }

    var path: ProjectRelativePath {
        switch self {
        case .host(let target): target.path
        case .remote(let path, _, _, _): path
        }
    }

    var vacant: Bool {
        switch self {
        case .host(let target): target.pin == nil
        case .remote(_, _, _, let original): original == nil
        }
    }

    func validate(grant: ProjectEditGrant) throws {
        switch self {
        case .host(let target):
            guard grant.remoteSelection == nil else { throw ProjectIO.changed }
            try target.validate(grant: grant)
        case .remote(let path, let selected, let seal, _):
            // Dispatch sees the frozen bytes. The helper rereads and
            // verifies the version before preparing a proposal.
            guard grant.remoteSelection != nil, grant == selected, grant.binding.access.includes(path.value),
                  seal.utf8.count == 64, seal.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw ProjectIO.changed }
        }
    }
}

/// A host-only command. Not Codable and never accepted on any client route.
struct ProjectToolEdit: Sendable {
    let input: ProjectEditInput
    let source: ProjectToolTarget
    let destination: ProjectToolTarget?
    let forceReview: Bool

    init(input: ProjectEditInput, source: ProjectEditTarget, destination: ProjectEditTarget?,
         forceReview: Bool = false) {
        self.init(input: input, offered: .host(source), destination: destination.map(ProjectToolTarget.host),
                  forceReview: forceReview)
    }

    init(input: ProjectEditInput, offered: ProjectToolTarget, destination: ProjectToolTarget?,
         forceReview: Bool = false) {
        self.input = input
        source = offered
        self.destination = destination
        self.forceReview = forceReview
    }

    // Only previously sealed edit intents use the multi-step protocol.
    // This is also its operation-ID lookup range on paired executors.
    static let maxSteps = 8

    /// Step zero must still find the journal written by older hosts. Neither
    /// an attempt ID nor a model nonce may change an operation's identity.
    static func operation(run: UUID, step: Int = 0) throws -> UUID {
        guard (0..<maxSteps).contains(step) else { throw ProjectIO.changed }
        var key = ["project.edits", run.uuidString]
        if step > 0 { key.append(String(step)) }
        return try OperationGateway.operationID(TaskBasis.fingerprint(key))
    }
}

/// Short-lived grants and versioned baselines, held only by this active attempt.
struct ProjectToolOffer: Sendable {
    struct File: Sendable {
        let reference: String
        let target: ProjectToolTarget
        let original: String?
        var forceReview = false
    }

    let nonce: String
    let files: [File]

    /// Directory plans are object-only. Model output cannot choose a folder,
    /// add a child, or turn this action into a file write.
    func directoryCommand(_ name: String, operation: UUID) throws -> ProjectToolEdit {
        guard files.count == 1, let file = files.first, file.target.vacant,
              file.target.path.value.utf8.elementsEqual(name.utf8) else { throw ProjectIO.changed }
        let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, name]))
        return ProjectToolEdit(input: .init(id: id, kind: .create, name: name), offered: file.target, destination: nil)
    }

    func commands(from text: String, run: UUID, intent: ProjectEditIntent,
                  grant: ProjectEditGrant, limitedTo userText: String?,
                  window: ProjectToolWindow? = nil) throws -> [ProjectToolEdit] {
        guard intent.directoryPath == nil else { throw ProjectToolProposal.Invalid() }
        let edits = try ProjectToolProposal.decode(text, nonce: nonce, offered: Set(files.map(\.reference)))
        return try commands(edits, run: run, step: 0, intent: intent, grant: grant, limitedTo: userText, window: window)
    }

    func commands(_ edits: [ProjectToolProposal], run: UUID, step: Int, intent: ProjectEditIntent,
                  grant: ProjectEditGrant, limitedTo userText: String?,
                  window: ProjectToolWindow?) throws -> [ProjectToolEdit] {
        let operation = try ProjectToolEdit.operation(run: run, step: step)
        guard edits.count <= ProjectEditBudget.hardItems else { throw ProjectToolProposal.Invalid() }
        var cost = 0
        return try edits.map { edit in
            try Task.checkCancellation()
            guard let file = files.first(where: { $0.reference == edit.reference }) else {
                throw ProjectToolProposal.Invalid()
            }
            let source = file.target.path.value
            let destination = files.first(where: { $0.reference == edit.destination })?.target
            let to = destination?.path.value
            guard destination?.vacant != false, grant.binding.access.allows(edit.kind, path: source, destination: to),
                  intent.allows(edit.kind, path: source, destination: to) else { throw ProjectToolProposal.Invalid() }
            if let userText, edit.kind == .modify {
                // No file context was supplied. Only the user's exact replacements
                // may select existing bytes in this case, never a model guess.
                guard let old = edit.old, !old.isEmpty, let new = edit.new, !new.isEmpty,
                      userText.range(of: old, options: .literal) != nil,
                      userText.range(of: new, options: .literal) != nil else { throw ProjectToolProposal.Invalid() }
            }
            let proposed = try edit.candidate(original: file.original, visible: window?.excerpt(file)?.range)
            // Reject an oversized proposal before sending candidates to a
            // resource device. Each executor also rechecks the actual bytes.
            let before = file.original ?? ""
            let after = edit.kind == .move ? before : (proposed ?? "")
            if edit.kind != .modify || !before.utf8.elementsEqual(after.utf8) {
                cost += before.utf8.count + after.utf8.count
                guard after.utf8.count <= ProjectEditBudget.hardFileBytes, cost <= ProjectEditBudget.hardTotalBytes
                else { throw ComponentAdapterError.limit }
            }
            let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, source]))
            let input = ProjectEditInput(id: id, kind: edit.kind, name: source, destination: to, text: proposed)
            return ProjectToolEdit(input: input, offered: file.target, destination: destination)
        }
    }
}

extension OperationGateway {
    /// Resolve names only from the admission ceiling. The directory filter is
    /// applied before descending. Model text cannot trigger another filesystem
    /// read or extend this batch.
    func projectToolOffer(claim: ClaimedReply, model: ModelProfile,
                          store: StateStore<ServerState>, continuing versions: [String: String]? = nil)
        async throws -> ProjectToolOffer {
        let state = await store.snapshot()
        try claim.validate(in: state, model: model)
        guard let pin = state.context.requests[claim.run.id], let original = pin.editIntent,
              model.kind.isLocal || (!original.needsDiscovery && pin.selection?.lookup == true) else { throw Denied() }
        let updates = pin.steering
        let intent = try original.reviewingDirectory(updates)
        let scope = try policy.scope(for: pin, in: state)
        func current() async throws -> ProjectEditGrant {
            try Task.checkCancellation()
            let latest = await store.snapshot()
            try claim.validate(in: latest, model: model)
            if intent.directoryPath != nil { try latest.checkEditSteering(claim.run.id, planned: updates) }
            return try original.validate(request: pin, run: claim.run, state: latest, workspace: registry.workspace)
        }
        func remote(_ grant: ProjectEditGrant) -> RemoteProjectTool? {
            guard grant.remoteSelection != nil else { return nil }
            return .init(gateway: self, store: store, claim: claim, model: model, grant: grant, intent: intent)
        }
        // A continuation can only reopen versions from the previous verified
        // results. Never enumerate again or include newly discovered objects.
        var paths = versions.map { Array($0.keys) } ?? intent.paths
        if versions != nil {
            guard model.kind.isLocal, intent.directoryPath == nil,
                  paths.allSatisfy({ intent.allows(.modify, path: $0) }) else { throw Denied() }
        }
        var directories = versions == nil && intent.needsDiscovery ? [""] : []
        var cursor = 0
        let maximum = ProjectEditBudget.hardItems * 2
        while cursor < directories.count {
            let directory = directories[cursor]
            cursor += 1
            let grant = try await current()
            let resource = remote(grant)
            let entries = try await resource?.list(directory)
            let children = try observed("project.edits.list", scope: scope, target: grant.grantor, key: directory) {
                if let entries { return entries }
                return try ProjectEditTarget.list(grant: grant, directory: directory)
            }
            for entry in children where intent.includes(entry) {
                if entry.hasSuffix("/") {
                    directories.append(String(entry.dropLast()))
                } else if !paths.contains(where: { $0.utf8.elementsEqual(entry.utf8) }) {
                    paths.append(entry)
                }
                guard paths.count <= maximum, directories.count <= maximum else { throw Denied() }
            }
        }
        guard !paths.isEmpty, paths.count <= maximum, versions != nil || intent.covers(paths) else { throw Denied() }
        var keys = Set<String>()
        var files = [ProjectToolOffer.File]()
        var total = 0
        for path in paths.sorted() {
            let grant = try await current()
            guard intent.includes(path), grant.binding.access.includes(path),
                  ProjectEditRiskPolicy.target(path) != .blocked,
                  keys.insert(try ProjectRelativePath(path).key).inserted else { throw Denied() }
            let vacant = intent.allows(.create, path: path) ||
                intent.paths.contains { intent.allows(.move, path: $0, destination: path) }
            let ref = "F\(files.count + 1)"
            let resource = remote(grant)
            let remoteFile = try await resource?.read(path, vacant: vacant, reference: ref)
            let file = try observed(vacant ? "project.edits.vacant" : "project.edits.read",
                                    scope: scope, target: grant.grantor, key: path) {
                if let remoteFile { return remoteFile }
                if vacant {
                    let target = try intent.directoryPath == nil ? ProjectEditTarget.vacant(grant: grant, path: path)
                        : ProjectEditTarget.directoryVacancy(grant: grant, path: path)
                    return ProjectToolOffer.File(reference: ref, target: .host(target), original: nil)
                }
                let snapshot = try ProjectEditTarget.read(grant: grant, path: path)
                guard ProjectEditRiskPolicy.content(snapshot.text) != .blocked else { throw Denied() }
                return ProjectToolOffer.File(reference: ref, target: .host(snapshot.target), original: snapshot.text)
            }
            if let versions {
                guard let original = file.original, LocalImport.digest(Data(original.utf8)) == versions[path]
                else { throw ProjectIO.changed }
            }
            total += file.original?.utf8.count ?? 0
            guard total <= ProjectEditBudget.hardTotalBytes else { throw ComponentAdapterError.limit }
            files.append(file)
        }
        return ProjectToolOffer(nonce: String(UUID().uuidString.prefix(8)), files: files)
    }
}
