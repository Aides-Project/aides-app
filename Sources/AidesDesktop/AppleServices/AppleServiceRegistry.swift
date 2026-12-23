import AidesCore
import Foundation

/// One registry per authenticated desktop session. Profiles come from the
/// executable's composition root. No class names or implementations are read
/// from a package, network request or preference.
@MainActor
final class AppleServiceRegistry {
    private let adapters: [String: any AppleServiceAdapter]
    private let session: @MainActor () -> AppleSession
    private let permits: @MainActor (String, String) -> Bool
    private var active: [String: UUID] = [:]
    private var delivered: [UUID: Date] = [:]
    private var recent: [String: [ContinuousClock.Instant]] = [:]
    private var probing = Set<String>()
    private var disconnected = false

    init(_ services: [any AppleServiceAdapter],
         session: @escaping @MainActor () -> AppleSession = { AppleDesktopSession.current },
         permits: @escaping @MainActor (String, String) -> Bool = { ApplePrivacy.permits(profile: $0, operation: $1) }) {
        let groups = Dictionary(grouping: services, by: { $0.profile })
        let known = Set(AppleRoute.all.map(\.profile))
        adapters = groups.filter { known.contains($0.key) && $0.value.count == 1 }.compactMapValues(\.first)
        self.session = session
        self.permits = permits
    }

    func suspend() {
        guard !disconnected else { return }
        active.removeAll()
        adapters.values.forEach { $0.disconnect() }
    }

    func disconnect() {
        suspend()
        disconnected = true
    }

    var interaction: AppleSession { session() }

    func capabilities() async throws -> AppleCapabilities {
        guard !disconnected else { throw AppleFailure.revoked }
        // Application discovery can cross process boundaries. One stalled app
        // must not starve registration or the other services on this Mac.
        let (stream, sink) = AsyncStream.makeStream(of: AppleServiceStatus.self)
        var reports = [String: AppleServiceStatus]()
        var tasks = [Task<Void, Never>]()
        for key in adapters.keys.sorted() where probing.insert(key).inserted {
            tasks.append(Task { [weak self] in
                guard let self else { return }
                defer { self.probing.remove(key) }
                guard !Task.isCancelled, !self.disconnected else { return }
                sink.yield(await self.status(key))
            })
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            sink.finish()
        }
        defer {
            sink.finish()
            timeout.cancel()
            tasks.forEach { $0.cancel() }
        }
        if !tasks.isEmpty {
            for await report in stream {
                reports[report.profile] = report
                if reports.count == tasks.count { break }
            }
        }
        try Task.checkCancellation()
        guard !disconnected else { throw AppleFailure.revoked }
        let services = adapters.keys.sorted().map { reports[$0] ?? AppleServiceStatus(profile: $0, access: .unavailable) }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return AppleCapabilities(os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                                 version: AidesVersion.current, session: session(), services: services)
    }

    private func status(_ profile: String) async -> AppleServiceStatus {
        let unavailable = AppleServiceStatus(profile: profile, access: .unavailable)
        let actions = AppleRoute.all.filter { $0.profile == profile && permits(profile, $0.operation) }.map(\.operation)
        guard !actions.isEmpty, let adapter = adapters[profile], adapter.profile == profile else { return unavailable }
        let reported = await adapter.status()
        guard reported.profile == profile, !disconnected else { return unavailable }
        let supported = actions.filter { reported.operations.contains($0) }
        let version = reported.version.flatMap { Self.safeText($0, limit: 64) ? $0 : nil }
        guard reported.access != .unavailable, !supported.isEmpty else {
            return AppleServiceStatus(profile: profile, access: .unavailable, version: version)
        }
        return AppleServiceStatus(profile: profile, access: reported.access, version: version, operations: supported)
    }

    private static func safeText(_ text: String, limit: Int) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.utf8.count <= limit && !normalized.isEmpty &&
            text.rangeOfCharacter(from: .controlCharacters) == nil && !normalized.hasPrefix("/") &&
            !normalized.hasPrefix("~/") && !normalized.lowercased().hasPrefix("file:")
    }

    private static func safeResource(_ text: String) -> Bool {
        safeText(text, limit: 1024) && !text.hasPrefix("~") && !text.contains("://")
    }

    private static func actions(_ call: AppleInvocation) throws -> [String] {
        guard !call.component.isEmpty, call.component.utf8.count <= 256 else { throw AppleFailure.invalid }
        guard try AppleInvocation.fitsInputBudget(call.input, profile:call.profile, operation:call.operation)
        else { throw AppleFailure.tooLarge }
        if call.authorization {
            guard call.operation == "selectSource", !call.mutation, call.resource.isEmpty,
                  call.caller == "view", call.input.objectValue?.count == 1,
                  let values = call.input["actions"]?.arrayValue, !values.isEmpty,
                  values.count <= AppleRoute.all.count else { throw AppleFailure.invalid }
            let names = values.compactMap(\.stringValue)
            guard Set(names).count == values.count,
                  names.allSatisfy({ AppleRoute.resolve(profile: call.profile, operation: $0) != nil })
            else { throw AppleFailure.invalid }
            return names
        }
        guard let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval == call.mutation,
              !call.mutation || call.approver != nil,
              safeResource(call.resource), call.input["resource"] == nil, route.accepts(input: call.input)
        else { throw AppleFailure.invalid }
        return [call.operation]
    }

    private func requireLive(_ call: AppleInvocation, expires: Date) throws {
        try Task.checkCancellation()
        guard !disconnected, active[call.profile] == call.id else { throw AppleFailure.revoked }
        guard expires > .now else { throw AppleFailure.timeout }
        switch session() {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
    }

    private func verifyAccess(_ call: AppleInvocation, actions: [String], expires: Date) async throws {
        try requireLive(call, expires: expires)
        let service = await status(call.profile)
        switch service.access {
        case .denied, .restricted: throw AppleFailure.unauthorized
        case .unavailable: throw AppleFailure.unavailable
        case .notDetermined where !call.authorization: throw AppleFailure.unauthorized
        case .writeOnly where !call.authorization:
            guard AppleRoute.resolve(profile: call.profile, operation: call.operation)?.action == "create"
            else { throw AppleFailure.unauthorized }
        default: break // Resource-specific limits are enforced by the adapter.
        }
        guard actions.allSatisfy(service.operations.contains) else { throw AppleFailure.unsupported }
    }

    private func check(_ call: AppleInvocation, expires: Date, lease: @Sendable () async throws -> Void) async throws {
        try requireLive(call, expires: expires)
        try await lease()
        try requireLive(call, expires: expires)
    }

    private func reserve(_ call: AppleInvocation, expires: Date) throws {
        guard !disconnected else { throw AppleFailure.revoked }
        guard expires > .now else { throw AppleFailure.timeout }
        delivered = delivered.filter { $0.value > .now }
        guard delivered[call.id] == nil else { throw AppleFailure.conflict }
        let now = ContinuousClock.now
        let history = (recent[call.profile] ?? []).filter { $0.duration(to: now) < .seconds(60) }
        guard history.count < 90, delivered.count < 512, active[call.profile] == nil else { throw AppleFailure.busy }
        recent[call.profile] = history + [now]
        active[call.profile] = call.id
        delivered[call.id] = expires
    }

    /// A mutation which returned without a verifiable, deliverable receipt
    /// cannot be retried as an ordinary cancellation or validation failure.
    func invoke(_ call: AppleInvocation, workspace: UUID, device: UUID, expires: Date,
                lease: @escaping @Sendable () async throws -> Void) async -> AppleResult {
        var entered = false
        var returned = false
        do {
            guard call.workspace == workspace, call.target == device else { throw AppleFailure.unauthorized }
            guard let adapter = adapters[call.profile] else { throw AppleFailure.unsupported }
            let actions = try Self.actions(call)
            try reserve(call, expires: expires)
            defer {
                if active[call.profile] == call.id { active[call.profile] = nil }
            }
            let validate: @Sendable () async throws -> Void = { [weak self] in
                guard let self else { throw AppleFailure.revoked }
                try await self.check(call, expires: expires, lease: lease)
            }
            try await verifyAccess(call, actions: actions, expires: expires)
            try await validate()
            try requireLive(call, expires: expires)
            let output: ComponentJSON
            entered = true
            if call.authorization {
                let selection = try await adapter.selectSource(.init(invocation: call, actions: actions,
                                                                      expires: expires, validate: validate))
                guard Self.safeResource(selection.resourceID), Self.safeText(selection.label, limit: 256)
                else { throw AppleFailure.invalid }
                output = .object(["resourceID": .string(selection.resourceID), "label": .string(selection.label)])
            } else {
                output = try await adapter.execute(.init(invocation: call, expires: expires, validate: validate))
            }
            returned = true
            try await verifyAccess(call, actions: actions, expires: expires)
            try await validate()
            try requireLive(call, expires: expires)
            guard output.objectValue != nil else { throw AppleFailure.invalid }
            guard try JSONEncoder().encode(output).count <= 1 << 20 else { throw AppleFailure.tooLarge }
            return AppleResult(value: output)
        } catch {
            if call.mutation && entered && (returned || !(error is AppleFailure)) {
                return AppleResult(failure: .unknown)
            }
            let failure = error as? AppleFailure ?? (error is CancellationError ? .cancelled : .unavailable)
            return AppleResult(failure: failure)
        }
    }
}
