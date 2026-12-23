import AidesCore
import AppKit
import Synchronization

/// Keep the entire transaction (including verification) exclusive per app.
/// Actor isolation alone is insufficient across async calls to the broker.
actor AutomationLane {
    private var active = Set<AutomationTarget>()

    func run<T: Sendable>(_ target: AutomationTarget, _ body: @Sendable () async throws -> T) async throws -> T {
        let until = ContinuousClock.now + .seconds(8)
        while active.contains(target) {
            guard ContinuousClock.now < until else { throw AppleFailure.busy }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        active.insert(target)
        defer { active.remove(target) }
        return try await body()
    }
}

/// NSWorkspace launches and macOS authorization prompts are asynchronous and
/// cannot be force-closed. Expire the request, never resume it on a late reply.
private final class AutomationWait<T: Sendable>: Sendable {
    private let signal = DispatchSemaphore(value: 0)
    private let result = Mutex<Result<T, any Error>?>(nil)

    func complete(_ response: Result<T, any Error>) {
        result.withLock { $0 = response }
        signal.signal()
    }

    func value(until deadline: DispatchTime) throws -> T {
        guard signal.wait(timeout: deadline) == .success, let response = result.withLock({ $0 }) else {
            throw AppleFailure.timeout
        }
        return try response.get()
    }
}

private final class AutomationGuard: Sendable {
    let deadline: DispatchTime = .now() + 48
    private let cancelled = Mutex(false)
    private let lease: @Sendable () async throws -> Void

    init(lease: @escaping @Sendable () async throws -> Void) {
        self.lease = lease
    }

    func cancel() { cancelled.withLock { $0 = true } }

    func remaining() throws -> TimeInterval {
        let now = DispatchTime.now()
        guard now < deadline else { throw AppleFailure.timeout }
        guard !cancelled.withLock({ $0 }) else { throw AppleFailure.cancelled }
        return Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
    }

    /// Called on a blocking GCD worker only, never on MainActor or a cooperative
    /// executor. Nothing on the main thread waits on the worker.
    func check(leaseRequired: Bool = true) throws {
        _ = try remaining()
        let wait = AutomationWait<Void>()
        let task = Task {
            do {
                if leaseRequired { try await lease() }
                try await AppleAutomation.requireSession()
                wait.complete(.success(()))
            } catch { wait.complete(.failure(error)) }
        }
        defer { task.cancel() }
        try wait.value(until: min(deadline, .now() + 6))
        _ = try remaining()
    }
}

enum AppleAutomation {
    private static let lane = AutomationLane()

    private struct Presentation {
        let binding: UUID
        let pid: pid_t
        let document: AEObject
        let copy: AutomationCopy
    }
    private static let presentation = Mutex<Presentation?>(nil)

    @MainActor
    static func requireSession() throws {
        switch AppleDesktopSession.current {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
    }

    static func forgetPresentation(binding: UUID) {
        presentation.withLock { state in
            if state?.binding == binding { state = nil }
        }
    }

    private static func worker<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                completion.resume(with: Result { try work() })
            }
        }
    }

    static func status(_ target: AutomationTarget) async -> AppleServiceStatus {
        // Deliberately independent of the execution lane. Broker lease checks
        // can request refreshed capabilities during an active transaction.
        do {
            return try await worker {
                guard ApplePrivacy.permits(profile: target.profile) else { throw AppleFailure.unavailable }
                let app = try AutomationApplication.resolve(target, discovery: true)
                let access: AppleAccess
                if target == .shortcuts { access = .authorized }
                else if let instance = try app.running() {
                    access = try app.permission(instance, prompt: false)
                } else {
                    access = .unknown // no launch to query a dormant target
                }
                return app.status(access)
            }
        } catch {
            return AppleServiceStatus(profile: target.profile, access: .unavailable)
        }
    }

    /// Only called from explicit native selection on the execution device.
    static func authorize(_ target: AutomationTarget, request: AppleSourceRequest) async throws -> AppleServiceStatus {
        let call = request.invocation
        guard target != .shortcuts, call.profile == target.profile, call.authorization,
              call.operation == "selectSource", call.caller == "view", !call.mutation, call.resource.isEmpty,
              !request.actions.isEmpty, Set(request.actions).count == request.actions.count,
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              request.actions.allSatisfy({ AppleRoute.resolve(profile: target.profile, operation: $0) != nil })
        else { throw AppleFailure.unauthorized }
        return try await lane.run(target) {
            // Waiting for another transaction, validating an application or
            // launching it can all outlive the selection on the initiating Mac.
            try await request.check()
            let guardrail = AutomationGuard { try await request.check() }
            return try await withTaskCancellationHandler {
                try await worker {
                    guard ApplePrivacy.permits(profile: target.profile) else { throw AppleFailure.unavailable }
                    let app = try AutomationApplication.resolve(target, discovery: false)
                    try guardrail.check()
                    let instance = try app.prepare(guardrail)
                    let wait = AutomationWait<AppleAccess>()
                    DispatchQueue.global(qos: .userInitiated).async {
                        wait.complete(Result {
                            try guardrail.check()
                            return try app.permission(instance, prompt: true)
                        })
                    }
                    let access = try wait.value(until: guardrail.deadline)
                    try guardrail.check()
                    guard access == .authorized else { throw AppleFailure.unauthorized }
                    return app.status(access)
                }
            } onCancel: { guardrail.cancel() }
        }
    }

    static func withShortcuts<T: Sendable>(_ body: @escaping @Sendable (URL) async throws -> T) async throws -> T {
        try await lane.run(.shortcuts) {
            let executable = try await worker {
                _ = try AutomationApplication.resolve(.shortcuts, discovery: false)
                return try AutomationApplication.shortcutExecutable()
            }
            try await requireSession()
            try Task.checkCancellation()
            let result = try await body(executable)
            try await requireSession()
            try Task.checkCancellation()
            return result
        }
    }

    static func perform<T: Sendable>(_ target: AutomationTarget, operation: String, files: [AutomationFile] = [],
                                     notes: AutomationNotes? = nil, binding: UUID? = nil,
                                     check: @escaping @Sendable () async throws -> Void,
                                     _ body: @escaping @Sendable (AutomationSession) throws -> T) async throws -> T {
        try await lane.run(target) {
            let guardrail = AutomationGuard(lease: check)
            return try await withTaskCancellationHandler {
                try await worker {
                    guard target != .shortcuts, ApplePrivacy.permits(profile: target.profile, operation: operation),
                          AppleRoute.resolve(profile: target.profile, operation: operation) != nil ||
                            target == .notes && operation == "selection" else { throw AppleFailure.unsupported }
                    let app = try AutomationApplication.resolve(target, discovery: false)
                    guard app.dictionary.supports(operation, for: target) else { throw AppleFailure.unsupported }
                    try guardrail.check()
                    let instance = try app.prepare(guardrail)
                    let pid = instance.processIdentifier
                    var lastCheck = DispatchTime.now()
                    let show = target == .keynote && ["present", "next", "previous", "stop"].contains(operation)
                    if show && binding == nil { throw AppleFailure.unauthorized }
                    let prior = presentation.withLock { state in
                        show && operation != "present" && state?.binding == binding && state?.pid == pid ? state : nil
                    }
                    try guardrail.check()
                    let session = try AutomationSession(
                        target: target, operation: operation, files: files, notes: notes,
                        terms: app.dictionary.codes, presenting: prior?.document, presentingCopy: prior?.copy,
                        preflight: { force in
                            let refresh = force || DispatchTime.now() >= lastCheck + 1
                            try guardrail.check(leaseRequired: refresh)
                            if refresh { lastCheck = .now() }
                            guard try app.permission(instance, prompt: false) == .authorized else {
                                throw AppleFailure.unauthorized
                            }
                            _ = try guardrail.remaining()
                        },
                        transport: { command, parameters in
                            let remaining = try guardrail.remaining()
                            return try command.send(to: pid, parameters: parameters, timeout: min(8, remaining))
                        }
                    )
                    let result = try session.run(body)
                    if show, let binding {
                        presentation.withLock { state in
                            if let document = session.presenting, let copy = session.presentationCopy {
                                state = Presentation(binding: binding, pid: pid, document: document, copy: copy)
                            } else { state = nil }
                        }
                    }
                    return result
                }
            } onCancel: { guardrail.cancel() }
        }
    }
}

private extension AutomationApplication {
    func status(_ access: AppleAccess) -> AppleServiceStatus {
        let operations = AppleRoute.all.filter {
            $0.profile == target.profile && dictionary.supports($0.operation, for: target)
        }.map(\.operation)
        return AppleServiceStatus(profile: target.profile, access: access, version: version, operations: operations)
    }

    func running() throws -> NSRunningApplication? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        guard apps.count <= 1 else { throw AppleFailure.conflict }
        if let app = apps.first { try validate(app) }
        return apps.first
    }

    func prepare(_ guardrail: AutomationGuard) throws -> NSRunningApplication {
        if let app = try running() { return app }
        let wait = AutomationWait<NSRunningApplication>()
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        options.promptsUserIfNeeded = false
        options.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: options) { app, _ in
            if let app { wait.complete(.success(app)) }
            else { wait.complete(.failure(AppleFailure.unavailable)) }
        }
        let app = try wait.value(until: min(guardrail.deadline, .now() + 10))
        try validate(app)
        return app
    }

    func permission(_ app: NSRunningApplication, prompt: Bool) throws -> AppleAccess {
        try validate(app)
        let receiver = AutomationDescriptor(processIdentifier: app.processIdentifier)
        let result = AEDeterminePermissionToAutomateTarget(receiver.aeDesc, typeWildCard, typeWildCard, prompt)
        switch result {
        case noErr: return .authorized
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        case OSStatus(errAEEventNotPermitted): return .denied
        default: throw AppleFailure.unavailable
        }
    }
}

extension AutomationCommand {
    func descriptor(to pid: pid_t, parameters: [String: AutomationDescriptor]) -> AutomationDescriptor {
        let event = AutomationDescriptor(eventClass: automationCode(String(rawValue.prefix(4))),
                                         eventID: automationCode(String(rawValue.suffix(4))),
                                         targetDescriptor: AutomationDescriptor(processIdentifier: pid),
                                         returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        for (key, value) in parameters { event.setParam(value, forKeyword: automationCode(key)) }
        return event
    }

    fileprivate func send(to pid: pid_t, parameters: [String: AutomationDescriptor], timeout: TimeInterval) throws -> AutomationDescriptor {
        let event = descriptor(to: pid, parameters: parameters)
        guard event.data.count < 2_097_152 else { throw AppleFailure.tooLarge }
        let reply: AutomationDescriptor
        do {
            reply = try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: timeout)
        } catch { throw Self.failure((error as NSError).code) }
        if let code = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, code != 0 {
            throw Self.failure(Int(code))
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject) ?? .null()
    }

    static func failure(_ code: Int) -> AppleFailure {
        switch code {
        case Int(errAEEventNotPermitted), Int(errAEEventWouldRequireUserConsent): .unauthorized
        case Int(errAETimeout): .timeout
        case Int(errAENoSuchObject), Int(errAEIllegalIndex): .conflict
        case Int(errAEEventNotHandled), Int(errAEWrongDataType): .unsupported
        case Int(userCanceledErr): .cancelled
        case Int(errAENoUserInteraction): .busy
        default: .unavailable
        }
    }
}
