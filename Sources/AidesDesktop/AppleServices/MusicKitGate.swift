import AidesCore
import MusicKit

/// Probing a Mac stops at the signed app and MusicAuthorization status.
/// Only explicit selection can prompt. Never retain an account decision
/// between operations or accept a token after permission was withdrawn.
@MainActor
struct MusicKitGate {
    struct Tokens {
        let developer: @MainActor () async throws -> String
        let user: @MainActor (String) async throws -> String
    }

    var configured: @MainActor () -> Bool = { ApplePrivacy.permits(profile: "apple.music") }
    var status: @MainActor () -> MusicAuthorization.Status = { MusicAuthorization.currentStatus }
    var request: @MainActor () async -> Void = { _ = await MusicAuthorization.request() }
    var library: @MainActor () async throws -> (subscribed: Bool, cloud: Bool) = {
        let subscription = try await MusicSubscription.current
        return (subscription.canPlayCatalogContent, subscription.hasCloudLibraryEnabled)
    }
    var tokens: @MainActor () -> Tokens = {
        let provider = DefaultMusicTokenProvider()
        return Tokens(developer: { try await provider.developerToken(options: []) },
                      user: { try await provider.userToken(for: $0, options: []) })
    }

    var access: AppleAccess {
        guard configured() else { return .unavailable }
        switch status() {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unavailable
        }
    }

    func authorize() async {
        guard !Task.isCancelled, access == .notDetermined else { return }
        await request()
    }

    private func requireAccess() throws {
        try Task.checkCancellation()
        guard access == .authorized else { throw AppleFailure.revoked }
    }

    func credentials() async throws -> LibraryMusicAccess {
        try Task.checkCancellation()
        switch access {
        case .authorized: break
        case .unavailable: throw AppleFailure.unavailable
        default: throw AppleFailure.unauthorized
        }
        do {
            let capability = try await library()
            try requireAccess()
            guard capability.subscribed, capability.cloud else { throw AppleFailure.unavailable }
            let provider = tokens()
            let developer = try await provider.developer()
            try requireAccess()
            guard LibraryMusicAccess.valid(developer) else { throw AppleFailure.unavailable }
            let user = try await provider.user(developer)
            try requireAccess()
            return try LibraryMusicAccess(developer: developer, user: user,
                                          subscribed: capability.subscribed, cloud: capability.cloud)
        } catch let failure as MusicTokenRequestError {
            switch failure {
            case .userTokenRevoked: throw AppleFailure.revoked
            case .userNotSignedIn, .permissionDenied, .privacyAcknowledgementRequired: throw AppleFailure.unauthorized
            default: throw AppleFailure.unavailable
            }
        } catch let failure as MusicSubscription.Error {
            switch failure {
            case .permissionDenied, .privacyAcknowledgementRequired: throw AppleFailure.unauthorized
            default: throw AppleFailure.unavailable
            }
        }
    }
}
