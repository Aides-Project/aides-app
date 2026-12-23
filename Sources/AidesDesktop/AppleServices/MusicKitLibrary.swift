import AidesCore
import AppKit
import MusicKit

struct LibraryMusicAccess: Sendable {
    let developer: String
    let user: String

    init(developer: String, user: String, subscribed: Bool, cloud: Bool) throws {
        guard subscribed, cloud else { throw AppleFailure.unavailable }
        guard !developer.isEmpty, !user.isEmpty else { throw AppleFailure.unauthorized }
        self.developer = developer
        self.user = user
    }
}

@MainActor
protocol MusicLibraryService {
    var access: AppleAccess { get }
    var musicVersion: String? { get }
    func authorize() async
    func credentials() async throws -> LibraryMusicAccess
    func send(_ endpoint: MusicEndpoint, using access: LibraryMusicAccess) async throws -> Data
    func locate(_ detail: URL) async throws
}

struct SystemMusicLibrary: MusicLibraryService {
    private static let music = URL(filePath: "/System/Applications/Music.app", directoryHint: .isDirectory)
    private static let bundleID = "com.apple.Music"

    var musicVersion: String? {
        guard let bundle = Bundle(url: Self.music), bundle.bundleIdentifier == Self.bundleID else { return nil }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    var access: AppleAccess {
        guard ApplePrivacy.permits(profile: "apple.music") else { return .unavailable }
        switch MusicAuthorization.currentStatus {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unavailable
        }
    }

    func authorize() async {
        if access == .notDetermined { _ = await MusicAuthorization.request() }
    }

    func credentials() async throws -> LibraryMusicAccess {
        guard access == .authorized else { throw AppleFailure.unauthorized }
        do {
            let subscription = try await MusicSubscription.current
            guard subscription.canPlayCatalogContent, subscription.hasCloudLibraryEnabled else {
                throw AppleFailure.unavailable
            }
            try Task.checkCancellation()
            guard access == .authorized else { throw AppleFailure.revoked }
            let provider = DefaultMusicTokenProvider()
            let developer = try await provider.developerToken(options: [])
            try Task.checkCancellation()
            guard access == .authorized else { throw AppleFailure.revoked }
            let user = try await provider.userToken(for: developer, options: [])
            return try LibraryMusicAccess(developer: developer, user: user,
                                          subscribed: subscription.canPlayCatalogContent,
                                          cloud: subscription.hasCloudLibraryEnabled)
        } catch let failure as MusicTokenRequestError {
            switch failure {
            case .userTokenRevoked: throw AppleFailure.revoked
            case .userNotSignedIn, .permissionDenied, .privacyAcknowledgementRequired: throw AppleFailure.unauthorized
            default: throw AppleFailure.unavailable
            }
        } catch let failure as MusicSubscription.Error {
            throw failure == .unknown ? AppleFailure.unavailable : AppleFailure.unauthorized
        }
    }

    func locate(_ detail: URL) async throws {
        guard musicVersion != nil else { throw AppleFailure.unavailable }
        guard access == .authorized else { throw AppleFailure.revoked }
        do {
            let application = try await NSWorkspace.shared.open([detail], withApplicationAt: Self.music,
                                                                configuration: .init())
            guard application.bundleIdentifier == Self.bundleID else { throw AppleFailure.unknown }
        } catch { throw AppleFailure.unknown }
    }

    func send(_ endpoint: MusicEndpoint, using credentials: LibraryMusicAccess) async throws -> Data {
        // Pin the exact MusicKit authorization checked for this binding. A
        // system account switch cannot retarget an in-flight write.
        var request = try endpoint.request()
        request.setValue("Bearer " + credentials.developer, forHTTPHeaderField: "Authorization")
        request.setValue(credentials.user, forHTTPHeaderField: "Music-User-Token")
        guard access == .authorized else { throw AppleFailure.revoked }
        try Task.checkCancellation()
        let response: (Int, Data)
        do {
            response = try await Self.fetch(request)
        } catch {
            if endpoint.expectedStatus != 200 { throw AppleFailure.unknown }
            throw error
        }
        try endpoint.validate(status: response.0)
        return response.1
    }

    private nonisolated static func fetch(_ request: URLRequest) async throws -> (Int, Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: MusicNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw AppleFailure.invalid }
        if ![200, 201].contains(http.statusCode) { return (http.statusCode, Data()) }
        guard http.mimeType == "application/json" else { throw AppleFailure.invalid }
        let limit = 2 << 20
        guard http.expectedContentLength <= limit else { throw AppleFailure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw AppleFailure.tooLarge }
            data.append(byte)
        }
        return (http.statusCode, data)
    }
}

private final class MusicNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
