import AidesCore
import SwiftUI
import Translation

/// A short-lived target-side window for system download consent and the
/// macOS 15 SwiftUI-only translation API. It never displays the selected text.
@MainActor
final class AppleTranslationWindow: NSObject, NSWindowDelegate {
    enum Mode: Sendable { case read(String), download }

    let pair: AppleTranslationPair
    let request: AppleServiceRequest
    let mode: Mode
    private(set) var started = false
    private(set) var prepared = false
    private var window: NSWindow?
    private var completion: CheckedContinuation<String?, Error>?

    init(pair: AppleTranslationPair, request: AppleServiceRequest, mode: Mode) {
        self.pair = pair
        self.request = request
        self.mode = mode
    }

    func run() async throws -> String? {
        try await request.check()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                let panel = NSWindow(contentViewController: NSHostingController(rootView: TranslationProgress(owner: self)))
                panel.styleMask = [.titled, .closable]
                panel.isReleasedWhenClosed = false
                panel.title = L10n.text("Apple Translation")
                panel.delegate = self
                window = panel
                panel.center()
                panel.makeKeyAndOrderFront(nil)
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        cancel()
    }

    func cancel() {
        // Closing the host window cannot undo a language download that
        // macOS may have accepted. A system denial is handled separately.
        if case .download = mode, started {
            finish(.failure(AppleFailure.unknown))
        } else {
            finish(.failure(AppleFailure.cancelled))
        }
    }

    private func finish(_ result: Result<String?, Error>) {
        guard let completion else { return }
        self.completion = nil
        window?.delegate = nil
        window?.close()
        window = nil
        completion.resume(with: result)
    }

    private func begin() async throws {
        try await request.check()
        guard completion != nil, !started else { throw AppleFailure.cancelled }
        started = true
    }

    private func didPrepare() {
        prepared = true
        finish(.success(nil))
    }

    // A SwiftUI session is valid only for this callback's lifetime. Do not
    // detach, store it, or use it again after the view has been dismissed.
    nonisolated func perform(_ session: AppleEngineSession) async {
        do {
            switch mode {
            case .read(let text):
                // Recheck after the window appears. A missing pack must never
                // enter the implicit download path of a SwiftUI translation.
                try await begin()
                guard await LanguageAvailability().status(from: pair.from, to: pair.to) == .installed
                else { throw AppleFailure.unavailable }
                guard await completion != nil else { throw AppleFailure.cancelled }
                try Task.checkCancellation()
                let response = try await session.translate(text)
                let translated = try SystemTranslationEngine.checked(response, text: text, pair: pair)
                await finish(.success(translated))
            case .download:
                try await begin()
                try Task.checkCancellation()
                try await session.prepareTranslation()
                await didPrepare()
            }
        } catch {
            await finish(.failure(error))
        }
    }
}

private struct TranslationProgress: View {
    let owner: AppleTranslationWindow
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 4) {
                    switch owner.mode {
                    case .download: Text(L10n.text("Preparing translation languages")).desktopUIFont(.headline)
                    case .read: Text(L10n.text("Translating on this Mac")).desktopUIFont(.headline)
                    }
                    Text(verbatim: owner.pair.source + " → " + owner.pair.target)
                        .desktopUIFont(.body).foregroundStyle(.secondary)
                }
            }
            if case .download = owner.mode {
                Text(L10n.text("Cancelling may not stop a download already accepted by macOS."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L10n.text("Cancel"), role: .cancel) { owner.cancel() }
                .keyboardShortcut(.cancelAction).desktopUIFont(.body)
                .accessibilityIdentifier("translation-progress-cancel")
        }
        .frame(idealWidth: 360, maxWidth: 440)
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .environment(\.desktopTypography, DesktopTypography(ui: uiSize))
        .translationTask(source: owner.pair.from, target: owner.pair.to, action: owner.perform)
        .onDisappear { owner.cancel() }
    }
}
