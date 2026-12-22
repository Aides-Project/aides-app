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
    enum AppStatus: Equatable {
        case idle, checking, current, available(String), failed, unavailable

        var message: String {
            switch self {
            case .idle: L10n.text("Check for Updates…")
            case .checking: L10n.text("Checking for updates…")
            case .available(let version): L10n.text("Aides \(version) is available to download.")
            case .current: L10n.text("There is no newer macOS installer available for this Mac.")
            case .failed: L10n.text("Could not check for updates. Try again later.")
            case .unavailable: L10n.text("App updates are unavailable in this build.")
            }
        }
    }

    private(set) var appStatus = AppStatus.idle
    private(set) var noticeStamp = UUID()
    private var componentHost: ComponentUpdateHost?
    private var componentStatus = ComponentUpdateResult.idle
    @ObservationIgnored private var componentTask: Task<Void, Never>?
    @ObservationIgnored private var metadataTask: Task<AppStatus, Never>?

    func componentResult(for host: ComponentUpdateHost?) -> ComponentUpdateResult {
        guard host != nil else { return .disconnected }
        guard componentStatus == .idle || host == componentHost else { return .changed }
        return componentStatus
    }

    func hostChanged(to host: ComponentUpdateHost?) {
        guard host != componentHost, componentStatus != .idle else { return }
        componentTask?.cancel()
        componentHost = nil
        componentStatus = .changed
    }

    func check(workspace: Workspace) {
        check(currentHost: { ComponentUpdateHost.current(workspace) },
              client: ComponentClient(workspace: workspace, area: nil),
              application: checkApp)
    }

    func check(currentHost: @escaping @MainActor () -> ComponentUpdateHost?, client: ComponentClient,
               application: @MainActor () -> Void) {
        let host = currentHost()
        guard host != componentHost || (appStatus != .checking && componentStatus != .checking) else { return }
        componentTask?.cancel()
        componentHost = host
        if let host {
            componentStatus = .checking
            componentTask = Task {
                guard !Task.isCancelled else { return }
                guard currentHost() == host else { hostChanged(to: currentHost()); return }
                let result = await ComponentUpdateResult.fresh(host, client: client)
                guard !Task.isCancelled else { return }
                guard currentHost() == host else { hostChanged(to: currentHost()); return }
                componentStatus = result
                noticeStamp = UUID()
            }
        } else {
            componentStatus = .disconnected
        }
        if appStatus != .checking {
            appStatus = .checking
            application()
        }
    }

    func finishAppCheck(_ status: AppStatus) {
        guard appStatus == .checking else { return }
        appStatus = status
    }

    private var manualUpdate: MacRelease.Available?
    private var sparkleHasUpdate = false
    @ObservationIgnored private var scheduledCheck: Task<Void, Never>?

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

    private var isAvailable: Bool {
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
            presentation.report = { [weak self] status in self?.finishAppCheck(status) }
            controller = SPUStandardUpdaterController(
                startingUpdater: true, updaterDelegate: presentation, userDriverDelegate: presentation
            )
            return
        }
#endif
        guard scheduledCheck == nil else { return }
        scheduledCheck = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                _ = await self?.refreshMetadata()
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
            }
        }
    }

    private func checkApp() {
        guard isAvailable else { finishAppCheck(.unavailable); return }
#if canImport(Sparkle)
        if usesSparkle {
            start()
            guard let controller else { finishAppCheck(.unavailable); return }
            if controller.updater.sessionInProgress, let status = presentation.sessionResult {
                finishAppCheck(status)
            }
            if controller.updater.canCheckForUpdates {
                controller.checkForUpdates(nil)
            } else if !controller.updater.sessionInProgress {
                finishAppCheck(.unavailable)
            }
            return
        }
#endif
        Task { finishAppCheck(await refreshMetadata()) }
    }

    var canDownload: Bool {
        if case .available = appStatus { return manualUpdate != nil }
        return false
    }

    func openUpdate() {
        if let manualUpdate {
            NSWorkspace.shared.open(manualUpdate.releaseURL)
        } else {
#if canImport(Sparkle)
            controller?.checkForUpdates(nil)
#endif
        }
    }

    private func refreshMetadata() async -> AppStatus {
        if let metadataTask { return await metadataTask.value }
        let task = Task { await fetchMetadata() }
        metadataTask = task
        defer { metadataTask = nil }
        return await task.value
    }

    private func fetchMetadata() async -> AppStatus {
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
            return manualUpdate.map { .available($0.version) } ?? .current
        } catch {
            manualUpdate = nil
            return .failed
        }
    }
}

#if canImport(Sparkle)
@MainActor
private final class UpdatePresentation: NSObject, SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    var report: ((DesktopUpdates.AppStatus) -> Void)?
    private(set) var sessionResult: DesktopUpdates.AppStatus?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        sessionResult = .available(item.displayVersionString)
        report?(.available(item.displayVersionString))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        sessionResult = .current
        report?(.current)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        report?(sessionResult ?? .failed)
        sessionResult = nil
    }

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
