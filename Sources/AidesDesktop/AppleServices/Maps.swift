import AidesCore
import AppKit

@MainActor
final class AppleMapsAdapter: AppleServiceAdapter {
    let profile = MapControl.profile
    private let provider: any AppleMapProvider
    private var pending: Pending?

    init(provider: any AppleMapProvider = AppleMapKit()) {
        self.provider = provider
    }

    func status() async -> AppleServiceStatus {
        let location = provider.locationEligible ? provider.locationAccess : .unavailable
        let actions = AppleMapGrant.actions.filter {
            switch $0 {
            case "locate": location == .authorized || location == .notDetermined
            case "open": provider.canOpen
            default: true
            }
        }
        return AppleServiceStatus(profile: profile, access: location == .authorized ? .authorized : .limited,
                                  operations: actions)
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let selection = try AppleMapGrant.selection(request)
        try await request.check()
        if request.actions.contains("open") && !provider.canOpen { throw AppleFailure.unavailable }
        if request.actions.contains("locate") {
            guard provider.locationEligible else { throw AppleFailure.unavailable }
            if provider.locationAccess == .notDetermined {
                try await provider.preparePrompt()
                try await request.check()
                guard provider.locationEligible else { throw AppleFailure.unavailable }
                guard case .authorized = try await perform(.authorizeLocation, expires: request.expires)
                else { throw AppleFailure.unauthorized }
                try await request.check()
            }
            try requireLocation()
        }
        return selection
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        let action = try AppleMapAction(call)
        try await request.check()
        switch action {
        case .authorizeLocation: throw AppleFailure.invalid
        case .locate: try requireLocation()
        case .open: guard provider.canOpen else { throw AppleFailure.unavailable }
        case .search, .route: break
        }
        let reply = try await perform(action, expires: request.expires)
        do {
            try await request.check()
            if action == .locate { try requireLocation() }
            return try reply.projection(for: call.operation)
        } catch {
            if case .open = action { throw AppleFailure.unknown }
            throw error
        }
    }

    private func requireLocation() throws {
        guard provider.locationEligible else { throw AppleFailure.unavailable }
        guard provider.locationAccess == .authorized else { throw AppleFailure.unauthorized }
    }

    private struct Pending {
        let id: UUID
        let opened: Bool
        let continuation: CheckedContinuation<AppleMapReply, Error>
        let timer: Task<Void, Never>
        var cancel: AppleMapCancellation?
    }

    func disconnect() {
        if let id = pending?.id { interrupt(id, .revoked) }
    }

    private func perform(_ action: AppleMapAction, expires: Date) async throws -> AppleMapReply {
        guard pending == nil else { throw AppleFailure.busy }
        let id = UUID()
        let opening: Bool
        if case .open = action { opening = true } else { opening = false }
        return try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw AppleFailure.cancelled }
            let seconds = min(action == .authorizeLocation ? 45 : 20, expires.timeIntervalSinceNow)
            guard seconds > 0 else { throw AppleFailure.timeout }
            return try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    self?.interrupt(id, .timeout)
                }
                pending = Pending(id: id, opened: opening, continuation: continuation, timer: timer)
                let cancel = provider.start(action) { [weak self] result in
                    // Surface MapKit throttling to this caller. Another request needs its own approval.
                    self?.finish(id, result, cancel: false)
                }
                if pending?.id == id { pending?.cancel = cancel }
            }
        } onCancel: {
            Task { @MainActor in self.interrupt(id, .cancelled) }
        }
    }

    private func interrupt(_ id: UUID, _ reason: AppleFailure) {
        // A launch may have succeeded even if the system callback was lost.
        finish(id, .failure(pending?.opened == true ? .unknown : reason), cancel: true)
    }

    private func finish(_ id: UUID, _ result: Result<AppleMapReply, AppleFailure>, cancel: Bool) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        request.timer.cancel()
        if cancel { request.cancel?() }
        request.continuation.resume(with: result.mapError { $0 as Error })
    }
}
