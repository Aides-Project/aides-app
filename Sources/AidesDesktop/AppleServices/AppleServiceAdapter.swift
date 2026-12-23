import AidesCore
import CoreGraphics
import Foundation

/// Only adapters shipped in the desktop application can implement this boundary.
/// Probes must not prompt, open applications, enumerate resources or fetch user data.
@MainActor
protocol AppleServiceAdapter: Sendable {
    var profile: String { get }
    func status() async -> AppleServiceStatus
    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection
    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON
    /// Discard transient UI and handles on lock, disconnect or workspace
    /// switch. A connection may resume with this adapter instance.
    func disconnect()
}

extension AppleServiceAdapter {
    func disconnect() {}
}

struct AppleSourceSelection: Sendable, Equatable {
    let resourceID: String
    let label: String
}

/// A check is live and scoped to one request. Call after user interaction, before
/// reading or mutating a resource, and before reading back the resulting state.
struct AppleServiceRequest: Sendable {
    let invocation: AppleInvocation
    let expires: Date
    private let validate: @Sendable () async throws -> Void

    init(invocation: AppleInvocation, expires: Date, validate: @escaping @Sendable () async throws -> Void) {
        self.invocation = invocation
        self.expires = expires
        self.validate = validate
    }

    func check() async throws {
        try Task.checkCancellation()
        guard expires > .now else { throw AppleFailure.timeout }
        try await validate()
        try Task.checkCancellation()
        guard expires > .now else { throw AppleFailure.timeout }
    }
}

/// The only adapter entry point allowed to acquire system access. Actions are
/// verified against the closed route table before presenting the native picker.
struct AppleSourceRequest: Sendable {
    private let request: AppleServiceRequest
    let actions: [String]
    var invocation: AppleInvocation { request.invocation }
    var expires: Date { request.expires }

    init(invocation: AppleInvocation, actions: [String], expires: Date,
         validate: @escaping @Sendable () async throws -> Void) {
        request = AppleServiceRequest(invocation: invocation, expires: expires, validate: validate)
        self.actions = actions
    }

    func check() async throws { try await request.check() }
}

@MainActor
enum AppleDesktopSession {
    static var current: AppleSession {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        // Login and console ownership alone remain true on a locked Mac.
        // Treat the optional additional WindowServer lock signal as a veto.
        return state(onConsole: session?[kCGSessionOnConsoleKey as String] as? Bool,
                     loggedIn: session?[kCGSessionLoginDoneKey as String] as? Bool,
                     locked: session?["CGSSessionScreenIsLocked"] as? Bool == true,
                     displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }

    static func state(onConsole: Bool?, loggedIn: Bool?, locked: Bool, displayAsleep: Bool) -> AppleSession {
        guard let onConsole, loggedIn == true else { return .headless }
        guard onConsole, !locked, !displayAsleep else { return .locked }
        return .interactive
    }
}
