import AidesCore
import Foundation

/// Only opaque fingerprints survive the review. A restart loses an outstanding
/// proposal and forces a fresh review. Reject concurrent reuse of a request ID.
actor GitReviews {
    static let shared = GitReviews()
    private var pending = [UUID: (ContinuousClock.Instant, String)]()

    func remember(_ id: UUID, _ fingerprint: String) throws {
        pending = pending.filter { $0.value.0 > .now }
        guard pending[id] == nil, pending.count < 256 else { throw ComponentAdapterError.conflict }
        pending[id] = (.now + .seconds(300), fingerprint)
    }

    func consume(_ id: UUID, _ fingerprint: String) throws {
        guard let item = pending.removeValue(forKey: id), item.0 > .now, item.1 == fingerprint else {
            throw ComponentAdapterError.conflict
        }
    }
}

struct GitPlan: Sendable {
    let repo: GitRead
    let query: GitQuery
    let review: String
    let fingerprint: String

    init(repo: GitRead, query: GitQuery) async throws {
        guard query.action.write, repo.reason.isEmpty, let identity = repo.snapshot.policy.identity,
              GitQuery.valid(repo.branch), repo.branch != "HEAD",
              repo.snapshot.directories[".git/refs/heads"] != nil else { throw ComponentAdapterError.denied }
        // Only a direct local HEAD is eligible. A symbolic branch chain
        // must never turn a reviewed change into a different ref update.
        let ref = ".git/refs/heads/" + repo.branch
        guard try Data(contentsOf: repo.snapshot.root.appending(path: ".git/HEAD"))
                == Data(("ref: refs/heads/" + repo.branch + "\n").utf8) else { throw ComponentAdapterError.denied }
        if repo.snapshot.stamps[ref] != nil {
            guard try Data(contentsOf: repo.snapshot.root.appending(path: ref)) == Data((repo.head + "\n").utf8)
            else { throw ComponentAdapterError.denied }
        }
        self.repo = repo
        self.query = query
        let stage = query.action == .stage
        let chosen = Set(query.paths.map { Data($0.utf8) })
        let staged = try await Self.staged(repo.tool)
        if stage {
            let available = Set(repo.changes.filter { $0.index.isEmpty && !$0.worktree.isEmpty }.map { Data($0.path.utf8) })
            guard chosen.isSubset(of: available), chosen.isDisjoint(with: staged) else { throw ComponentAdapterError.conflict }
        } else {
            guard chosen == staged else { throw ComponentAdapterError.conflict }
        }
        let index = repo.snapshot.stamps[".git/index"] ?? ""
        var lines = ["Git · " + query.action.rawValue + " · " + repo.alias,
                     "HEAD " + repo.branch + " " + (repo.head.isEmpty ? "(initial)" : repo.head),
                     "Index SHA-256 " + (index.split(separator: ":").last.map(String.init) ?? "(empty)"),
                     "Identity " + identity]
        if !stage { lines.append("Message " + String(reflecting: query.message)) }
        let selected = query.paths.sorted()
        var args = ["diff","--cached","--no-renames","--no-textconv","--no-ext-diff","--stat","--"]
        let resultingIndex: [Data:Data]
        if stage {
            // Rehearse exactly the selected literal paths in the private copy.
            let before = try await Self.entries(repo.tool)
            _ = try await repo.tool.run(["add","--"] + selected)
            let after = try await Self.entries(repo.tool)
            let delta = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
            guard delta == chosen, try await Self.staged(repo.tool) == staged.union(chosen) else {
                throw ComponentAdapterError.conflict
            }
            resultingIndex = after
        } else {
            resultingIndex = try await Self.entries(repo.tool)
        }
        for path in selected {
            guard repo.snapshot.directories[path] == nil else { throw ComponentAdapterError.denied }
            let stamp = repo.snapshot.stamps[path] ?? ""
            let blob = resultingIndex[Data(path.utf8)].map { String(decoding: $0, as: UTF8.self) } ?? "(deleted)"
            lines.append("Path " + String(reflecting: path) + " · index " + blob + " · worktree SHA-256 " +
                         (stamp.split(separator: ":").last.map(String.init) ?? "(absent)"))
        }
        args += selected
        let summary = try await repo.tool.run(args, limit: 12 << 10)
        lines.append(String(decoding: summary, as: UTF8.self))
        review = lines.joined(separator: "\n")
        guard review.utf8.count <= 32_768 else { throw ComponentAdapterError.limit }
        fingerprint = try TaskBasis.fingerprint([review, try TaskBasis.fingerprint(repo.snapshot.directories),
                                                try TaskBasis.fingerprint(repo.snapshot.stamps)])
    }

    static func staged(_ tool: GitTool) async throws -> Set<Data> {
        let bytes = try await tool.run(["diff","--cached","--name-only","-z","--no-renames",
                                       "--no-textconv","--no-ext-diff","--"])
        return Set(bytes.split(separator: 0).map { Data($0) })
    }

    static func entries(_ tool: GitTool) async throws -> [Data:Data] {
        let listing = try await tool.run(["ls-files","--stage","-z"], limit: 2 << 20)
        var entries = [Data:Data]()
        for item in listing.split(separator: 0) {
            let fields = item.split(separator: 9, maxSplits: 1)
            guard fields.count == 2, fields[0].starts(with:"100".utf8),
                  entries.updateValue(Data(fields[0]),forKey:Data(fields[1])) == nil else {
                throw ComponentAdapterError.denied
            }
        }
        return entries
    }

    /// Create objects only in the private copy. No update-ref, user hooks,
    /// commit message in process arguments, checkout, cleanup or network.
    func prepare() async throws -> (Data, String) {
        let root = repo.snapshot.root
        if query.action == .stage {
            return (try Data(contentsOf:root.appending(path:".git/index")),repo.head)
        }
        let tree = try await object(["write-tree"])
        let message = ".git/aides-message"
        try Data((query.message + "\n").utf8).write(to:root.appending(path:message), options:.withoutOverwriting)
        let parent = repo.head.isEmpty ? [] : ["-p",repo.head]
        let head = try await object(["commit-tree",tree] + parent + ["-F",message])
        let changed = try await repo.tool.run(["diff-tree","--root","--no-commit-id","--name-only","-r",
                                               "--no-renames","-z",head,"--"])
        guard Set(changed.split(separator:0).map({ Data($0) })) == Set(query.paths.map({ Data($0.utf8) })) else {
            throw ComponentAdapterError.conflict
        }
        return (Data((head + "\n").utf8),head)
    }

    private func object(_ arguments: [String]) async throws -> String {
        let result = try await repo.tool.run(arguments, limit: 128)
        let id = String(decoding:result, as:UTF8.self).trimmingCharacters(in:.newlines)
        guard GitQuery.objectID(id) else { throw ComponentAdapterError.failed }
        return id
    }
}
