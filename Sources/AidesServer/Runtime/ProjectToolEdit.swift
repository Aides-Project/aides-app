import AidesCore
import Foundation

/// A host-only command. Not Codable and never accepted on any client route.
struct ProjectToolEdit: Sendable {
    let input: ProjectEditInput
    let source: ProjectEditTarget
    let destination: ProjectEditTarget?

    static func operation(run: UUID) throws -> UUID {
        try OperationGateway.operationID(TaskBasis.fingerprint(["project.edits", run.uuidString]))
    }
}

/// Short-lived grants and versioned baselines, held only by this active attempt.
struct ProjectToolOffer: Sendable {
    struct File: Sendable {
        let reference: String
        let target: ProjectEditTarget
        let original: String?
    }

    let nonce: String
    let files: [File]

    func commands(from text: String, run: UUID, intent: ProjectEditIntent,
                  grant: ProjectEditGrant, limitedTo userText: String?) throws -> [ProjectToolEdit] {
        let edits = try ProjectToolProposal.decode(text, nonce: nonce, offered: Set(files.map(\.reference)))
        let operation = try ProjectToolEdit.operation(run: run)
        guard edits.count <= ProjectEditBudget.hardItems else { throw ProjectToolProposal.Invalid() }
        return try edits.map { edit in
            try Task.checkCancellation()
            guard let file = files.first(where: { $0.reference == edit.reference }) else {
                throw ProjectToolProposal.Invalid()
            }
            let source = file.target.path.value
            let destination = files.first(where: { $0.reference == edit.destination })?.target
            let to = destination?.path.value
            guard destination?.pin == nil, grant.binding.access.allows(edit.kind, path: source, destination: to),
                  intent.allows(edit.kind, path: source, destination: to) else { throw ProjectToolProposal.Invalid() }
            if let userText, edit.kind == .modify {
                // No file context was supplied. Only the user's exact replacements
                // may select existing bytes in this case, never a model guess.
                guard let old = edit.old, !old.isEmpty, let new = edit.new, !new.isEmpty,
                      userText.range(of: old, options: .literal) != nil,
                      userText.range(of: new, options: .literal) != nil else { throw ProjectToolProposal.Invalid() }
            }
            let proposed = try edit.candidate(original: file.original)
            let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, source]))
            let input = ProjectEditInput(id: id, kind: edit.kind, name: source, destination: to, text: proposed)
            return ProjectToolEdit(input: input, source: file.target, destination: destination)
        }
    }
}

extension OperationGateway {
    /// Resolve names only from the admission ceiling. The directory filter is
    /// applied before descending. Model text cannot trigger another filesystem
    /// read or extend this batch.
    func projectToolOffer(claim: ClaimedReply, model: ModelProfile,
                          store: StateStore<ServerState>) async throws -> ProjectToolOffer {
        let state = await store.snapshot()
        try claim.validate(in: state, model: model)
        guard let pin = state.context.requests[claim.run.id], let intent = pin.editIntent,
              model.kind.isLocal || (!intent.needsDiscovery && pin.selection?.lookup == true) else { throw Denied() }
        let scope = try policy.scope(for: pin, in: state)
        func current() async throws -> ProjectEditGrant {
            try Task.checkCancellation()
            let latest = await store.snapshot()
            try claim.validate(in: latest, model: model)
            return try intent.validate(request: pin, run: claim.run, state: latest, workspace: registry.workspace)
        }
        var paths = intent.paths
        var directories = intent.needsDiscovery ? [""] : []
        var cursor = 0
        let maximum = ProjectEditBudget.hardItems * 2
        while cursor < directories.count {
            let directory = directories[cursor]
            cursor += 1
            let grant = try await current()
            let children = try observed("project.edits.list", scope: scope, target: grant.grantor, key: directory) {
                try ProjectEditTarget.list(grant: grant, directory: directory)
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
        guard !paths.isEmpty, paths.count <= maximum, intent.covers(paths) else { throw Denied() }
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
            let file = try observed(vacant ? "project.edits.vacant" : "project.edits.read",
                                    scope: scope, target: grant.grantor, key: path) {
                let ref = "F\(files.count + 1)"
                if vacant {
                    let target = try ProjectEditTarget.vacant(grant: grant, path: path)
                    return ProjectToolOffer.File(reference: ref, target: target, original: nil)
                }
                let snapshot = try ProjectEditTarget.read(grant: grant, path: path)
                guard ProjectEditRiskPolicy.content(snapshot.text) != .blocked else { throw Denied() }
                return ProjectToolOffer.File(reference: ref, target: snapshot.target, original: snapshot.text)
            }
            total += file.original?.utf8.count ?? 0
            guard total <= ProjectEditBudget.hardTotalBytes else { throw Denied() }
            files.append(file)
        }
        return ProjectToolOffer(nonce: String(UUID().uuidString.prefix(8)), files: files)
    }
}
