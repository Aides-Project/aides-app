import AidesCore
import AidesExecution
import Foundation

protocol ReviewerRuntime: Sendable {
    func retainOnlyResidentModel(modelID: String?) async
    func warm(_ location: MLXModelLocation) async throws
    func hasLoaded(modelID: String) async -> Bool
}

extension MLXRuntime: ReviewerRuntime {}

/// Only a configured, exact catalog variant can be resident. A stale warm-up
/// must never mark a replacement ready, including a switch back to the same ID.
actor ReviewerResidency {
    private let runtime: any ReviewerRuntime
    private var revision = -1
    private var selection: OperationReviewerSelection?
    private var status: OperationReviewerStatus.State = .disabled
    private var loading: Task<Void, Never>?

    init(runtime: any ReviewerRuntime = MLXRuntime.shared) {
        self.runtime = runtime
    }

    func retains(_ variant: String) -> Bool { selection?.model.rawValue == variant }

    func state(for expected: OperationReviewerSelection?) async -> OperationReviewerStatus.State {
        guard let expected else { return .disabled }
        guard expected == selection else { return .loading }
        guard status == .ready else { return status }
        let loaded = await runtime.hasLoaded(modelID: expected.model.rawValue)
        guard expected == selection, loaded else { return .unavailable }
        return .ready
    }

    func apply(_ choice: OperationReviewerSelection?, at revision: Int, library: LocalModelLibrary) async {
        guard revision > self.revision else { return }
        self.revision = revision
        loading?.cancel()
        loading = nil
        selection = choice
        status = choice == nil ? .disabled : .loading
        await runtime.retainOnlyResidentModel(modelID: choice?.model.rawValue)
        guard let choice, self.revision == revision else { return }
        let runtime = self.runtime
        loading = Task(priority: .utility) { [weak self] in
            let result: OperationReviewerStatus.State
            do {
                try Task.checkCancellation()
                try await library.warmReviewer(choice.model, runtime: runtime)
                result = await runtime.hasLoaded(modelID: choice.model.rawValue) ? .ready : .unavailable
            } catch MLXRuntimeError.insufficientMemory {
                result = .insufficientMemory
            } catch {
                result = await library.isAvailable(choice.model.rawValue) ? .unavailable : .missing
            }
            guard !Task.isCancelled else { return }
            await self?.finish(result, revision: revision)
        }
    }

    private func finish(_ state: OperationReviewerStatus.State, revision: Int) {
        guard revision == self.revision else { return }
        loading = nil
        status = state
    }
}
