import AidesCore
import AppKit
import AuthenticationServices

/// The callback endpoint and sanitized errors are fixed by the reviewed service.
@MainActor final class AppLinkBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// Capture the initiating scene before waiting for the host. A new key
    /// window or a replacement editor cannot take ownership of this request.
    @MainActor final class Presentation {
        private weak var owner: WorkspacePresentation?
        private weak var original: NSWindow?

        init(_ owner: WorkspacePresentation) {
            self.owner = owner
            original = owner.window
        }

        var window: NSWindow? {
            guard let original, owner?.window === original, original.isVisible,
                  original.attachedSheet == nil else { return nil }
            return original
        }
    }

    let window: NSWindow
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL,any Error>?

    enum Service: Sendable {
        case trakt, xero
        var callback: ASWebAuthenticationSession.Callback {
            switch self {
            case .trakt: .https(host: TraktAppLink.host, path: TraktAppLink.path)
            case .xero: .https(host: XeroAppLink.host, path: XeroAppLink.path)
            }
        }

        func failure(cancelled: Bool) -> any Error {
            switch self {
            case .trakt: cancelled ? TraktSignIn.Failure.cancelled : TraktSignIn.Failure.unavailable
            case .xero: cancelled ? XeroSignIn.Failure.cancelled : XeroSignIn.Failure.unavailable
            }
        }
    }
    private let service: Service

    init(window: NSWindow, service: Service) {
        self.window = window
        self.service = service
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func run(_ url: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let browser = ASWebAuthenticationSession(url:url,
                    callback:service.callback) { [weak self, service] target,error in
                    // Never propagate a system error with its URL or userInfo.
                    let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    let result: Result<URL,any Error>
                    if let target, error == nil { result = .success(target) }
                    else { result = .failure(service.failure(cancelled: cancelled)) }
                    Task { @MainActor in self?.finish(result) }
                }
                self.session = browser
                browser.presentationContextProvider = self
                browser.prefersEphemeralWebBrowserSession = true
                if !browser.start() { finish(.failure(service.failure(cancelled: false))) }
            }
        } onCancel: {
            Task { @MainActor in
                self.session?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<URL,any Error>) {
        let reply = continuation
        continuation = nil
        session = nil
        reply?.resume(with:result)
    }
}
