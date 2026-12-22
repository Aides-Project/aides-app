import Foundation
import AidesCore

/// One instance per service. No response cache. Only concurrent readers with
/// identical, already-authorized inputs can join a live operation.
actor WidgetReads {
    private struct Flight {
        let id: UUID
        let work: Task<Void, Never>
        var waiting: [UUID:CheckedContinuation<CJ, any Error>]
    }
    private var flights = [String:Flight]()

    /// Subject checks are intentionally outside this fingerprint. Both callers
    /// must independently satisfy them before joining and after completion.
    static func key(page: ComponentBinding, connector: ComponentBinding, operation: CJ, input: CJ,
                    state: ServerState) throws -> String {
        guard let workspace = state.workspaceID, let installed = state.installed?[connector.component],
              let generation = installed.generation, let grants = state.components.settings[connector.id],
              let settings = state.components.settings[page.id] else { throw ComponentAdapterError.denied }
        let account = grants["connection"]?.uuid.flatMap { state.components.connections[$0] }
        let dataset = grants["dataset"]?.uuid.flatMap { state.components.datasets[$0] }
        let ceiling = [workspace.uuidString, state.components.areaEpochs?[page.area]?.uuidString ?? "", generation.uuidString, try TaskBasis.fingerprint(page),
                       try TaskBasis.fingerprint(connector), try TaskBasis.fingerprint(settings),
                       try TaskBasis.fingerprint(grants), try TaskBasis.fingerprint(account),
                       try TaskBasis.fingerprint(operation), try TaskBasis.fingerprint(input),
                       dataset?.id.uuidString ?? "", String(dataset?.revision ?? -1)]
        return try TaskBasis.fingerprint(ceiling)
    }

    func join(key: String, execute: @escaping @Sendable () async throws -> CJ) async throws -> CJ {
        let subscriber = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.waiting[subscriber] = continuation
                    return
                }
                let id = UUID()
                let work = Task {
                    do {
                        // Let simultaneous desktop refreshes join even when a
                        // local storage query can finish within one executor turn.
                        try await Task.sleep(for:.milliseconds(12))
                        let result = try await execute()
                        complete(key, id:id, result:.success(result))
                    } catch { complete(key,id:id,result:.failure(error)) }
                }
                flights[key] = Flight(id:id,work:work,waiting:[subscriber:continuation])
            }
        } onCancel: {
            Task { await self.cancel(key, subscriber:subscriber) }
        }
    }

    private func complete(_ key:String, id:UUID, result:Result<CJ,any Error>) {
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        for subscriber in flight.waiting.values { subscriber.resume(with:result) }
    }

    private func cancel(_ key:String, subscriber:UUID) {
        guard let waiter = flights[key]?.waiting.removeValue(forKey:subscriber) else { return }
        waiter.resume(throwing:CancellationError())
        if flights[key]?.waiting.isEmpty == true {
            flights.removeValue(forKey:key)?.work.cancel()
        }
    }
}
