import AidesCore
import Foundation
import Observation

/// A decision is tied to one review. A reversal names the original verified
/// rows. Neither can grant access, supply a path or carry replacement bytes.
enum EditSubmission: Equatable {
    case decision(ProjectEditReviewRequest)
    case reverse(ProjectEditReverseRequest)

    func valid(for results: ProjectEditResults, now: Date) -> Bool {
        switch self {
        case .decision(let request):
            guard let batch = results.reviews.first(where: { $0.id == request.id }) else { return false }
            return results.editDecision(batch, selection: Set(request.selected), now: now) == self
        case .reverse(let request):
            return results.reversal(request.action, items: request.selected, id: request.id, now: now) == self
        }
    }
}

extension ProjectEditResults {
    func reversible(_ action: ProjectEditDirection, now: Date = .now) -> [ProjectEditFile] {
        files.filter { file in
            guard file.status == .verified, file.reason == nil,
                  let deadline = file.expires, deadline > now else { return false }
            return switch action {
            case .undo: !file.undone && file.canUndo && !file.canRedo
            case .redo: file.undone && file.canRedo && !file.canUndo
            case .apply: false
            }
        }
    }

    func reversal(_ action: ProjectEditDirection, items: [UUID], id: UUID = UUID(),
                  now: Date = .now) -> EditSubmission? {
        let selection = Set(items)
        guard revision > 0, (1...ProjectEditBudget.hardItems).contains(items.count),
              selection.count == items.count, Set(files.map(\.id)).count == files.count,
              selection.isSubset(of: reversible(action, now: now).map(\.id)) else { return nil }
        return .reverse(.init(id: id, revision: revision, action: action, selected: items))
    }

    func editDecision(_ review: ProjectEditReview, selection: Set<UUID>, now: Date = .now) -> EditSubmission? {
        let eligible = Set(review.selected)
        let rows = files.filter { $0.operation == review.id }
        guard revision > 0, review.expires > now, review.sequence == 1,
              review.fingerprint.utf8.count == 64, reviews.contains(review),
              Set(reviews.map(\.id)).count == reviews.count, Set(files.map(\.id)).count == files.count,
              (1...ProjectEditBudget.hardItems).contains(eligible.count), eligible.count == review.selected.count,
              rows.count == eligible.count, selection.isSubset(of: eligible),
              rows.allSatisfy({ $0.status == .pending && $0.action == review.action && eligible.contains($0.id) })
        else { return nil }
        return .decision(.init(revision: revision, id: review.id, fingerprint: review.fingerprint,
                               sequence: review.sequence, selected: review.selected.filter(selection.contains)))
    }
}

@MainActor extension ServerClient {
    /// A file can change externally without advancing this run's revision.
    /// Re-read before submitting, never silently shrink or retarget a choice.
    func submitEdit(_ submission: EditSubmission, observed: ProjectEditResults,
                    current: () -> Bool) async throws {
        guard !Task.isCancelled, current(), credential != nil,
              submission.valid(for: observed, now: .now) else { throw CancellationError() }
        let fresh = try await editResults(observed.run)
        guard !Task.isCancelled, current() else { throw CancellationError() }
        guard fresh == observed, submission.valid(for: fresh, now: .now)
        else { throw ServerError.response(status: 409, message: "") }
        let route = ["tasks", observed.run.uuidString, "edit-results"]
        let result: ProjectEditResults
        switch submission {
        case .decision(let decision): result = try await post(route + ["decision"], body: decision)
        case .reverse(let action): result = try await post(route + ["reverse"], body: action)
        }
        guard !Task.isCancelled, current() else { throw CancellationError() }
        guard result.run == observed.run, result.chat == observed.chat, result.project == observed.project,
              result.area == observed.area, result.target == observed.target, result.binding == observed.binding,
              result.revision > observed.revision else { throw ServerError.invalidResponse }
        // Never toggle UI state optimistically. All windows read the current
        // authorized result, including on a lost or malformed response.
    }
}

/// The server serializes devices. Also gate clicks synchronously between
/// windows on this Mac, including a detail sheet and its underlying card.
@MainActor @Observable
final class EditActionGate {
    struct Key: Hashable {
        let workspace: UUID
        let run: UUID
    }

    static let shared = EditActionGate()
    private var pending = Set<Key>()
    func busy(_ key: Key) -> Bool { pending.contains(key) }
    private var warning: (key: Key, stale: Bool)?
    func clear(_ key: Key) { if warning?.key == key { warning = nil } }
    func warn(_ key: Key, error: Error) {
        if case ServerError.response(409, _) = error { warning = (key, true) }
        else { warning = (key, false) }
    }
    func notice(for key: Key) -> String? {
        guard let warning, warning.key == key else { return nil }
        return warning.stale ? ccText("Targets or access changed. Check again", "目标或权限已变更，重新核对") :
            ccText("Result uncertain. Check connection and refresh", "尚未核实结果，请检查连接并刷新")
    }
    func begin(_ key: Key) -> Bool {
        clear(key)
        return pending.insert(key).inserted
    }
    func finish(_ key: Key) { pending.remove(key) }
}
