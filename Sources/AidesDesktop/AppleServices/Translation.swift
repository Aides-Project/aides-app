import AidesCore
import CryptoKit
import Foundation
import Network
import Translation

/// No model, language detection, or implicit destination belongs to this adapter.
/// Only the explicit download operation can start a language installation.
struct AppleTranslationPair: Sendable {
    let source: String
    let target: String
    var from: Locale.Language { .init(identifier: source) }
    var to: Locale.Language { .init(identifier: target) }

    init(_ input: ComponentJSON) throws {
        func code(_ key: String) throws -> String {
            guard let value = input[key]?.stringValue, value.utf8.count <= 11,
                  value.wholeMatch(of: /[a-z]{2,3}(-[A-Z][a-z]{3})?(-[A-Z]{2})?/) != nil,
                  let language = value.split(separator: "-").first,
                  Locale.LanguageCode.isoLanguageCodes.contains(.init(String(language)))
            else { throw AppleFailure.invalid }
            return value
        }
        source = try code("source")
        target = try code("target")
    }

    func result(_ status: LanguageAvailability.Status, text: String? = nil) throws -> ComponentJSON {
        let state: String
        switch status {
        case .installed: state = "installed"
        case .supported: state = "supported"
        case .unsupported: state = "unsupported"
        @unknown default: throw AppleFailure.unavailable
        }
        var output: [String: ComponentJSON] = [
            "engine": .string("apple"), "source": .string(source), "target": .string(target), "status": .string(state)
        ]
        if let text {
            guard text.utf8.count <= 65536 else { throw AppleFailure.tooLarge }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppleFailure.unavailable }
            output["text"] = .string(text)
        }
        return .object(output)
    }
}

@MainActor
protocol AppleTranslationEngine: AnyObject {
    func availability(_ pair: AppleTranslationPair) async -> LanguageAvailability.Status
    func translate(_ text: String, pair: AppleTranslationPair, request: AppleServiceRequest) async throws -> String
    func prepare(_ pair: AppleTranslationPair, request: AppleServiceRequest) async throws
}

@MainActor
final class AppleTranslationAdapter: AppleServiceAdapter {
    let profile = "apple.translation"
    private let operations = ["availability", "translate", "download"]
    private let engine: any AppleTranslationEngine
    private var active: Task<ComponentJSON, Error>?

    init(engine: any AppleTranslationEngine) { self.engine = engine }

    func status() async -> AppleServiceStatus {
        // Translation.framework is present on every supported Mac (macOS 15+).
        // Language pairs are checked on demand, never during discovery.
        AppleServiceStatus(profile: profile, access: .authorized, operations: operations)
    }

    // There is one on-device service, not a user account or a file grant.
    // The opaque reference has no authority without the live P12 grant and lease.
    private func reference(_ call: AppleInvocation) -> String {
        let scope = [call.workspace, call.target, call.area, call.installation, call.binding, call.generation]
        let key = ([profile] + scope.map(\.uuidString) + [call.component]).joined(separator: ":")
        return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, call.operation == "selectSource",
              call.resource.isEmpty, !call.mutation, call.caller == "view",
              !request.actions.isEmpty, request.actions.allSatisfy(operations.contains)
        else { throw AppleFailure.invalid }
        try await request.check()
        return AppleSourceSelection(resourceID: reference(call), label: L10n.text("Apple Translation"))
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        guard active == nil else { throw AppleFailure.busy }
        try Task.checkCancellation()
        let task = Task { try await self.process(request) }
        active = task
        defer { if active == task { active = nil } }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw AppleFailure.cancelled
        }
    }

    func disconnect() {
        active?.cancel()
        active = nil
    }

    private func process(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        guard call.profile == profile, !call.authorization, call.resource == reference(call),
              let route = AppleRoute.resolve(profile: profile, operation: call.operation),
              route.callers.contains(call.caller), call.mutation == route.requiresApproval,
              !call.mutation || call.approver != nil else { throw AppleFailure.unauthorized }
        let pair = try AppleTranslationPair(call.input)
        let selection: String?
        if call.operation == "translate" {
            guard call.input.objectValue?.count == 3, let text = call.input["text"]?.stringValue,
                  !text.utf8.contains(0), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw AppleFailure.invalid }
            guard text.utf8.count <= 12288 else { throw AppleFailure.tooLarge }
            selection = text
        } else {
            guard call.input.objectValue?.count == 2 else { throw AppleFailure.invalid }
            selection = nil
        }
        try await request.check()
        let availability = await engine.availability(pair)
        try await request.check()
        switch call.operation {
        case "availability":
            return try pair.result(availability)
        case "translate":
            guard let selection else { throw AppleFailure.invalid }
            guard availability == .installed else {
                throw availability == .unsupported ? AppleFailure.unsupported : AppleFailure.unavailable
            }
            let translated = try await engine.translate(selection, pair: pair, request: request)
            try await request.check()
            return try pair.result(.installed, text: translated)
        case "download":
            if availability == .installed { return try pair.result(.installed) }
            guard availability == .supported else { throw AppleFailure.unsupported }
            try await engine.prepare(pair, request: request)
            // prepareTranslation may return while a download is still in progress.
            // Never report installation without a fresh, authorized system read.
            do {
                try await request.check()
                let verified = await engine.availability(pair)
                try await request.check()
                guard verified == .installed else { throw AppleFailure.unknown }
                return try pair.result(verified)
            } catch { throw AppleFailure.unknown }
        default:
            throw AppleFailure.unsupported
        }
    }
}

// Qualify here, outside the SwiftUI file. The desktop already has a
// TranslationSession form and AppKit imports ApplicationServices.Translation.
typealias AppleEngineSession = Translation.TranslationSession

extension AppleTranslationAdapter {
    convenience init() { self.init(engine: SystemTranslationEngine()) }
}

@MainActor
final class SystemTranslationEngine: AppleTranslationEngine {
    func availability(_ pair: AppleTranslationPair) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: pair.from, to: pair.to)
    }

    func translate(_ text: String, pair: AppleTranslationPair, request: AppleServiceRequest) async throws -> String {
        do {
            if #available(macOS 26, *) {
                return try await Self.installed(text, pair: pair)
            }
            // macOS 15 can obtain a session only from a SwiftUI translation task.
            let window = AppleTranslationWindow(pair: pair, request: request, mode: .read(text))
            guard let result = try await window.run() else { throw AppleFailure.unavailable }
            return result
        } catch { throw Self.failure(error) }
    }

    // Observe reachability only for an approved download. No probe URL, no
    // network dependency for the installed-language path.
    private nonisolated static func checkDownloadPath() async throws {
        let monitor = NWPathMonitor()
        let (stream, updates) = AsyncStream.makeStream(of: NWPath.Status.self)
        monitor.pathUpdateHandler = { path in
            updates.yield(path.status)
            updates.finish()
        }
        defer { monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "Aides.Translation.Download"))
        for await status in stream {
            try Task.checkCancellation()
            if status == .unsatisfied { throw AppleFailure.offline }
            return
        }
        throw AppleFailure.cancelled
    }

    func prepare(_ pair: AppleTranslationPair, request: AppleServiceRequest) async throws {
        try await Self.checkDownloadPath()
        let window = AppleTranslationWindow(pair: pair, request: request, mode: .download)
        do {
            _ = try await window.run()
            // Apple can return immediately for a download already in progress.
            // Poll only installation status. Never repeat a download request.
            for _ in 0..<20 {
                try await request.check()
                if await availability(pair) != .supported { return }
                guard request.expires.timeIntervalSinceNow > 2 else { break }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            if window.prepared { throw AppleFailure.unknown }
            throw Self.failure(error, downloading: window.started)
        }
    }

    @available(macOS 26, *)
    private nonisolated static func installed(_ text: String, pair: AppleTranslationPair) async throws -> String {
        let session = AppleEngineSession(installedSource: pair.from, target: pair.to)
        guard !session.canRequestDownloads else { throw AppleFailure.unavailable }
        let cancellation = SessionCancellation(session: session)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let response = try await session.translate(text)
            try Task.checkCancellation()
            return try checked(response, text: text, pair: pair)
        } onCancel: { cancellation.stop() }
    }

    // Only the documented cancellation operation can cross into the cancellation
    // handler while translate is suspended. Never share this single-use session
    // with another translator or retain a SwiftUI session past its view.
    @available(macOS 26, *)
    private struct SessionCancellation: @unchecked Sendable {
        let session: AppleEngineSession
        func stop() { session.cancel() }
    }

    nonisolated static func checked(_ result: AppleEngineSession.Response, text: String,
                                    pair: AppleTranslationPair) throws -> String {
        guard result.sourceText == text, result.sourceLanguage.isEquivalent(to: pair.from),
              result.targetLanguage.isEquivalent(to: pair.to) else { throw AppleFailure.conflict }
        return result.targetText
    }

    nonisolated static func failure(_ error: Error, downloading: Bool = false) -> AppleFailure {
        if let failure = error as? AppleFailure { return failure }
        if #available(macOS 26, *) {
            if TranslationError.alreadyCancelled ~= error { return .cancelled }
            if TranslationError.notInstalled ~= error { return .unavailable }
        }
        switch error {
        case is CancellationError, CocoaError.userCancelled, URLError.cancelled: return .cancelled
        case URLError.notConnectedToInternet, URLError.dataNotAllowed: return .offline
        case URLError.networkConnectionLost: return downloading ? .unknown : .offline
        case URLError.timedOut: return downloading ? .unknown : .timeout
        case TranslationError.unsupportedSourceLanguage, TranslationError.unsupportedTargetLanguage,
             TranslationError.unsupportedLanguagePairing: return .unsupported
        case TranslationError.nothingToTranslate, TranslationError.unableToIdentifyLanguage: return .invalid
        default: return downloading ? .unknown : .unavailable
        }
    }
}
