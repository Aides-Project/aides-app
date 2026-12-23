import AidesCore
import CryptoKit
import Foundation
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
