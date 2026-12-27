import AidesCore
import Foundation

/// Inner payload on the authenticated project-edit-device channel. No
/// filesystem identity, local absolute URL, ticket or executable command.
enum RemoteDiskCommand: Codable, Sendable {
    case list(ProjectEditIntent, String)
    case read(ProjectEditIntent, String, Bool)
    case prepare(ProjectEditIntent, [RemoteDiskEdit])
    case status(ProjectEditIntent)
    // A single-step helper must reject this payload rather than treating
    // a later step or a mandatory-review hint as an ordinary first batch.
    case prepareStep(ProjectEditIntent, Int, [RemoteDiskEdit])
    case statusStep(ProjectEditIntent, Int)
    case apply(ProjectEditIntent, String)
    case history(RemoteDiskHistory)
    case recall(ProjectEditHistoryScope)
}

struct RemoteDiskFile: Codable, Sendable {
    let path: String
    let seal: String
    let original: String?
    var forceReview: Bool?
}

struct RemoteDiskEdit: Codable, Sendable {
    let input: ProjectEditInput
    let source: String
    let destination: String?
    var forceReview: Bool?

    /// Match the host planner's idempotency semantics. Caller-supplied input
    /// IDs are not authoritative. The operation and source derive each ID.
    static func fingerprint(_ edits: [Self]) throws -> String {
        guard (1...ProjectEditBudget.hardItems).contains(edits.count) else { throw ProjectIO.changed }
        var bytes = 0
        let hashes = try edits.map { edit -> String in
            let input = edit.input
            bytes += input.text?.utf8.count ?? 0
            guard !input.model, bytes <= ProjectEditBudget.hardTotalBytes,
                  input.text.map({ $0.utf8.count <= ProjectEditBudget.hardFileBytes }) ?? true
            else { throw ProjectIO.changed }
            return try TaskBasis.fingerprint([
                input.kind.rawValue, input.name, TaskBasis.fingerprint(input.destination),
                TaskBasis.fingerprint(input.text), edit.source, TaskBasis.fingerprint(edit.destination)
            ] + (edit.forceReview == true ? ["review"] : []))
        }
        return try TaskBasis.fingerprint(hashes)
    }
}

struct RemoteDiskPlan: Codable, Sendable {
    let plan: ProjectEditPlan?
    let results: ProjectEditResults?
    let automatic: Bool
    let decided: Bool

    /// Non-merged, byte-free witnesses. The host must independently check
    /// the cumulative budget even when history shows a single net change.
    let prior: [[ProjectEditItem]]?

    private static func projected(_ items: [ProjectEditItem]) -> [ProjectEditItem] {
        items.map {
            ProjectEditItem(id: $0.id, kind: $0.kind, name: $0.name, destination: $0.destination,
                            before: nil, after: nil, beforeDigest: $0.beforeDigest, afterDigest: $0.afterDigest,
                            beforeBytes: $0.beforeBytes, afterBytes: $0.afterBytes, status: $0.status, reason: $0.reason,
                            directoryPaths: $0.directoryPaths)
        }
    }

    init(batch: ProjectEditBatch?, results: ProjectEditResults?, automatic: Bool, prior: [ProjectEditBatch] = []) {
        var copy = batch?.plan
        copy?.items = Self.projected(batch?.plan.items ?? [])
        self.prior = prior.isEmpty ? nil : prior.map { Self.projected($0.plan.items) }
        self.plan = copy
        self.results = results
        self.automatic = automatic
        self.decided = batch?.selected != nil
    }
}
