import AidesCore
import Foundation

#if DEBUG
/// Scoped negative-path tests use a disposable journal, an in-memory
/// credential and a recording helper that never mints a real invitation.
struct LocalPairingFixture: Sendable {
    @TaskLocal static var current: LocalPairingFixture?
    let store: WorkspaceConnectionStore
    let credential: AccountCredential?
    let helper: @MainActor @Sendable (String, [String]) throws -> String
}
#endif

/// Never infer "new" from a missing credential, a failed request, a saved
/// transition, the device name, or a count of currently paired devices.
enum LocalPairing {
    case reconnect
    case firstCreation(WorkspaceIdentity)
    case ownerConfirmed(WorkspaceIdentity)

    @MainActor
    func open<Snapshot>(identity: WorkspaceIdentity, expectedDevice: UUID?,
                        read: () throws -> AccountCredential?,
                        reconnect: (AccountCredential) async throws -> Snapshot,
                        enroll: () async throws -> (AccountCredential, Snapshot)) async throws
        -> (AccountCredential, Snapshot) {
        switch self {
        case .ownerConfirmed(let target), .firstCreation(let target):
            guard target == identity else { throw ConnectionChangeError.workspaceChanged }
        case .reconnect: break
        }
        if case .firstCreation = self {
            guard expectedDevice == nil else { throw ConnectionChangeError.invalidProgress }
            return try await enroll()
        }

        let previous: AccountCredential?
        do { previous = try read() }
        catch is DecodingError { previous = nil }
        if let previous, expectedDevice == nil || expectedDevice == previous.deviceID {
            do { return (previous, try await reconnect(previous)) }
            catch let failure as ServerError where failure.isUnauthorized { }
        }
        guard case .ownerConfirmed = self else {
            throw ConnectionChangeError.authorizationRevoked(local: true)
        }
        return try await enroll()
    }
}
