import AidesCore
import AppKit
import Foundation
import Observation

#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
@Observable
final class DesktopUpdates {
    private var manualStatus: ManualStatus?

    var manualMessage: String? {
        switch manualStatus {
        case .checking: L10n.text("An update check is already in progress.")
        case .available(let version): L10n.text("Aides \(version) is available to download.")
        case .upToDate: L10n.text("There is no newer macOS installer available for this Mac.")
        case .failed: L10n.text("Could not check for updates. Try again later.")
        case nil: nil
        }
    }

    private enum ManualStatus {
        case checking
        case available(String)
        case upToDate
        case failed
    }
    private var manualUpdate: MacRelease.Available?
    private var sparkleHasUpdate = false
    @ObservationIgnored private var scheduledCheck: Task<Void, Never>?
    @ObservationIgnored private var checkingMetadata = false

    var hasUpdate: Bool { sparkleHasUpdate || manualUpdate != nil }

    private var installedVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        return URLSession(configuration: configuration)
    }()

    private static var architecture: String {
#if arch(arm64)
        "arm64"
#else
        "x86_64"
#endif
    }

#if canImport(Sparkle)
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private let presentation = UpdatePresentation()
#endif

    var isAvailable: Bool {
        usesSparkle || MacRelease.supports(installedVersion: installedVersion)
    }

    private var usesSparkle: Bool {
#if canImport(Sparkle)
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") is String
#else
        false
#endif
    }

    func start() {
        guard isAvailable else { return }
#if canImport(Sparkle)
        if usesSparkle {
            guard controller == nil else { return }
            presentation.setAvailability = { [weak self] available in self?.sparkleHasUpdate = available }
            controller = SPUStandardUpdaterController(
                startingUpdater: true, updaterDelegate: nil, userDriverDelegate: presentation
            )
            return
        }
#endif
        guard scheduledCheck == nil else { return }
        scheduledCheck = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await self?.refreshMetadata(showStatus: false)
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
            }
        }
    }

    func check() {
#if canImport(Sparkle)
        if usesSparkle {
            start()
            controller?.checkForUpdates(nil)
            return
        }
#endif
        Task { await refreshMetadata(showStatus: true) }
    }

    func openUpdate() {
        if let manualUpdate {
            NSWorkspace.shared.open(manualUpdate.releaseURL)
        } else {
            check()
        }
    }

    func dismissManualMessage() { manualStatus = nil }

    private func refreshMetadata(showStatus: Bool) async {
        guard !checkingMetadata else {
            if showStatus { manualStatus = .checking }
            return
        }
        checkingMetadata = true
        defer { checkingMetadata = false }
        do {
            let channel = MacRelease.Channel.current
            var request = URLRequest(url: channel.latestURL)
            request.setValue(channel == .github ? "application/vnd.github+json" : "application/json", forHTTPHeaderField: "Accept")
            request.setValue("Aides", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await Self.session.bytes(for: request, delegate: NoUpdateRedirects())
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.url == channel.latestURL, response.expectedContentLength <= channel.limit else {
                throw URLError(.badServerResponse)
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < channel.limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
            manualUpdate = try channel.update(from: data, after: installedVersion, build: build, architecture: Self.architecture)
            if showStatus {
                if let manualUpdate {
                    manualStatus = .available(manualUpdate.version)
                } else {
                    manualStatus = .upToDate
                }
            }
        } catch {
            manualUpdate = nil
            if showStatus { manualStatus = .failed }
        }
    }

}

#if canImport(Sparkle)
@MainActor
private final class UpdatePresentation: NSObject, SPUStandardUserDriverDelegate {
    var setAvailability: ((Bool) -> Void)?

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        Task { @MainActor in setAvailability?(true) }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in setAvailability?(false) }
    }
}
#endif


private final class NoUpdateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
