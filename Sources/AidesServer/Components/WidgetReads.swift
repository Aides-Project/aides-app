import Foundation
import AidesCore

/// One instance per service. No response cache. Only concurrent readers with
/// identical, already-authorized inputs can join a live operation.
actor WidgetReads {
    #if DEBUG
    // Observe admitted work without handing the test a value or a grant.
    @TaskLocal static var beforeProjection: (@Sendable () async throws -> Void)?
    #endif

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
        let revisions = try state.datasetRevisions(connector)
        let ceiling = [workspace.uuidString, state.componentEpoch(page)?.uuidString ?? "", generation.uuidString, try TaskBasis.fingerprint(page),
                       try TaskBasis.fingerprint(connector), try TaskBasis.fingerprint(settings),
                       try TaskBasis.fingerprint(grants), try TaskBasis.fingerprint(account),
                       try TaskBasis.fingerprint(operation), try TaskBasis.fingerprint(input),
                       try TaskBasis.fingerprint(revisions)]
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
                        #if DEBUG
                        try await Self.beforeProjection?()
                        #endif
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

extension WidgetReads {
    /// Widget rendering consumes component-owned data. HTTP is handled only
    /// by the authorized published-cache branch; scripts may read local storage.
    static func requireLocalProjection(_ operation: CJ, child: Bool) throws {
        let effects = Set(operation["effects"]?.strings ?? [])
        guard let execution = operation["execution"], effects.contains("read"),
              effects.isSubset(of: ["read", "outbound"]) else { throw ComponentAdapterError.denied }
        switch execution["adapter"]?.text {
        case "storage" where effects == ["read"]: return
        case "javascript" where !child && effects == ["read"]: return
        case "http" where !child && execution["refresh"] == .bool(true): return
        case "host" where !child:
            // Some service readers can project an existing sync checkpoint.
            // They get neither an outbound transport nor account secrets.
            if execution["capability"] == .string("service"), execution["action"] == .string("read") { return }
            if effects == ["read"], ["file", "system", "format", "command", "content", "account"]
                .contains(execution["capability"]?.text ?? "") { return }
            fallthrough
        default: throw ComponentAdapterError.denied
        }
    }
}
