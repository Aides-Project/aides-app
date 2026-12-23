import AidesCore
import Foundation
import Testing
import Translation
@testable import AidesDesktop

@MainActor
struct AppleTranslationTests {
    private final class Engine: AppleTranslationEngine {
        var status = LanguageAvailability.Status.installed
        var probes = 0
        var downloads = 0
        var translated = [String]()
        var output = "早上好！"
        var installs = true
        var error: AppleFailure?
        var wait = false

        func availability(_ pair: AppleTranslationPair) async -> LanguageAvailability.Status {
            probes += 1
            return status
        }

        func translate(_ text: String, pair: AppleTranslationPair, request: AppleServiceRequest) async throws -> String {
            translated.append(text)
            if wait { try? await Task.sleep(for: .seconds(5)) }
            if let error { throw error }
            return output
        }

        func prepare(_ pair: AppleTranslationPair, request: AppleServiceRequest) async throws {
            downloads += 1
            if let error { throw error }
            if installs { status = .installed }
        }
    }

    private let engine: Engine
    private let adapter: AppleTranslationAdapter
    private let workspace = UUID(), target = UUID(), area = UUID()
    private let installation = UUID(), binding = UUID(), generation = UUID()
    private let pair: [String: ComponentJSON] = ["source": .string("en"), "target": .string("zh-Hans")]
    private let selected = "Good morning!\n🌅"

    init() {
        let engine = Engine()
        self.engine = engine
        adapter = AppleTranslationAdapter(engine: engine)
    }

    private func call(_ operation: String, _ resource: String, input: [String: ComponentJSON],
                      caller: String = "view", approved: Bool = true, device: UUID? = nil,
                      revision: UUID? = nil, expires: Date = .distantFuture,
                      check: @escaping @Sendable () async throws -> Void = {}) -> AppleServiceRequest {
        let invocation = AppleInvocation(
            workspace: workspace, origin: UUID(), host: nil, approver: approved ? UUID() : nil,
            target: device ?? target, area: area, project: nil, component: "translator", installation: installation,
            binding: binding, generation: revision ?? generation, resource: resource, profile: adapter.profile,
            operation: operation, input: .object(input), mutation: operation == "download",
            authorization: operation == "selectSource", caller: caller
        )
        return AppleServiceRequest(invocation: invocation, expires: expires, validate: check)
    }

    private func grant() async throws -> String {
        let actions = await adapter.status().operations
        let invocation = call("selectSource", "", input: ["actions": .array(actions.map(ComponentJSON.string))]).invocation
        let source = try await adapter.selectSource(.init(invocation: invocation, actions: actions, expires: .distantFuture) {})
        return source.resourceID
    }

    private var input: [String: ComponentJSON] { pair.merging(["text": .string(selected)]) { $1 } }

    @Test func probesOnlyExplicitLanguagePairsAndDoesNotStartDownloads() async throws {
        let key = try await grant()
        #expect(!key.contains(target.uuidString))
        #expect(engine.probes == 0)
        engine.status = .supported
        let value = try await adapter.execute(call("availability", key, input: pair, caller: "agent"))
        #expect(value["status"] == .string("supported"))
        await #expect(throws: AppleFailure.unavailable) { try await adapter.execute(call("translate", key, input: input)) }
        engine.status = .unsupported
        let unsupported = try await adapter.execute(call("availability", key, input: pair))
        #expect(unsupported["status"] == .string("unsupported"))
        await #expect(throws: AppleFailure.unsupported) { try await adapter.execute(call("translate", key, input: input)) }
        await #expect(throws: AppleFailure.unsupported) { try await adapter.execute(call("download", key, input: pair)) }
        #expect(engine.downloads == 0 && engine.translated.isEmpty)
    }

    @Test func translatesOnlyTheSelectionAndReturnsNoOriginalOrStableIDs() async throws {
        let key = try await grant()
        let value = try await adapter.execute(call("translate", key, input: input, caller: "agent"))
        #expect(engine.translated == [selected])
        #expect(value == .object(["engine": .string("apple"), "source": .string("en"), "target": .string("zh-Hans"),
                                  "status": .string("installed"), "text": .string("早上好！")]))
        engine.output = String(repeating: "汉", count: 22000)
        await #expect(throws: AppleFailure.tooLarge) { try await adapter.execute(call("translate", key, input: input)) }
        #expect(engine.downloads == 0)
    }

    @Test func rejectsWrongDeviceGenerationAndExpiredGrant() async throws {
        let key = try await grant()
        for request in [
            call("translate", key, input: input, device: UUID()),
            call("translate", key, input: input, revision: UUID()),
            call("translate", "", input: input),
            call("download", key, input: pair, caller: "agent"),
            call("download", key, input: pair, approved: false)
        ] {
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request) }
        }
        let expired = call("translate", key, input: input, expires: .distantPast)
        await #expect(throws: AppleFailure.timeout) { try await adapter.execute(expired) }
        for failure in [AppleFailure.locked, .headless, .offline, .revoked] {
            let request = call("translate", key, input: input) { throw failure }
            await #expect(throws: failure) { try await adapter.execute(request) }
        }
        #expect(engine.probes == 0)
    }

    @Test func rejectsUnknownFieldsMalformedLanguagesAndOversizedUTF8() async throws {
        let key = try await grant()
        for fields: [String: ComponentJSON] in [
            ["source": .string("auto")], ["target": .string("en_US")], ["source": .string("en\n")],
            ["target": .string("xx")], ["source": .bool(false)], ["model": .string("cloud")],
            ["text": .number(0)], ["text": .string(" \n")], ["text": .string("a\0b")], ["file": .string("text")]
        ] {
            let request = call("translate", key, input: input.merging(fields) { $1 })
            await #expect(throws: AppleFailure.invalid) { try await adapter.execute(request) }
        }
        await #expect(throws: AppleFailure.invalid) { try await adapter.execute(call("download", key, input: input)) }
        await #expect(throws: AppleFailure.invalid) { try await adapter.execute(call("availability", key, input: input)) }
        let large = pair.merging(["text": .string(String(repeating: "🦉", count: 3073))]) { $1 }
        await #expect(throws: AppleFailure.tooLarge) { try await adapter.execute(call("translate", key, input: large)) }
        #expect(engine.probes == 0)
    }

    @Test func downloadsOnlyAfterApprovalAndVerifiesInstallation() async throws {
        let key = try await grant()
        let request = call("download", key, input: pair)
        engine.status = .supported
        let value = try await adapter.execute(request)
        #expect(value["status"] == .string("installed"))
        #expect(engine.downloads == 1 && engine.probes == 2)
        _ = try await adapter.execute(call("download", key, input: pair))
        #expect(engine.downloads == 1)
        engine.status = .supported
        engine.installs = false
        await #expect(throws: AppleFailure.unknown) { try await adapter.execute(call("download", key, input: pair)) }
        for error in [AppleFailure.offline, .cancelled] {
            engine.error = error
            await #expect(throws: error) { try await adapter.execute(call("download", key, input: pair)) }
        }
        #expect(engine.downloads == 4 && engine.translated.isEmpty)
    }

    private actor Lease {
        private var left = 2
        func check() throws {
            guard left > 0 else { throw AppleFailure.revoked }
            left -= 1
        }
    }

    @Test func rechecksLateResults() async throws {
        let key = try await grant()
        let lease = Lease()
        let request = call("translate", key, input: input) { try await lease.check() }
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(request) }
        #expect(engine.translated == [selected])
    }

    @Test func disconnectAndCancellationDropLateTextAndAllowANewSession() async throws {
        let key = try await grant()
        engine.wait = true
        for index in 1...2 {
            let request = call("translate", key, input: input)
            let task = Task { try await adapter.execute(request) }
            for _ in 0..<500 where engine.translated.count < index {
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(engine.translated.count == index)
            if index == 1 { adapter.disconnect() } else { task.cancel() }
            await #expect(throws: AppleFailure.cancelled) { try await task.value }
        }
        engine.wait = false
        let value = try await adapter.execute(call("translate", key, input: input))
        #expect(value["text"] == .string(engine.output))
    }

    @Test func systemErrorMappingDoesNotExposeTheFrameworkMessage() {
        let map = SystemTranslationEngine.failure
        #expect(map(TranslationError.unsupportedSourceLanguage, false) == .unsupported)
        #expect(map(TranslationError.unsupportedTargetLanguage, false) == .unsupported)
        #expect(map(TranslationError.unsupportedLanguagePairing, false) == .unsupported)
        #expect(map(TranslationError.nothingToTranslate, false) == .invalid)
        #expect(map(CancellationError(), true) == .cancelled)
        #expect(map(CocoaError(.userCancelled), true) == .cancelled)
        #expect(map(URLError(.notConnectedToInternet), true) == .offline)
        #expect(map(URLError(.timedOut), true) == .unknown)
        #expect(map(URLError(.timedOut), false) == .timeout)
        #expect(map(TranslationError.internalError, true) == .unknown)
        #expect(map(TranslationError.internalError, false) == .unavailable)
        if #available(macOS 26, *) {
            #expect(map(TranslationError.notInstalled, false) == .unavailable)
            #expect(map(TranslationError.alreadyCancelled, false) == .cancelled)
        }
    }

    @Test func checksActualPairAndSourceWithoutPublishingUnexpectedText() throws {
        let languages = try AppleTranslationPair(.object(pair))
        let response = AppleEngineSession.Response(
            sourceLanguage: .init(identifier: "en-US"), targetLanguage: .init(identifier: "zh-CN"),
            sourceText: selected, targetText: "早上好！", clientIdentifier: nil)
        #expect(try SystemTranslationEngine.checked(response, text: selected, pair: languages) == "早上好！")
        #expect(throws: AppleFailure.conflict) {
            try SystemTranslationEngine.checked(response, text: "different selection", pair: languages)
        }
        let other = try AppleTranslationPair(.object(["source": .string("en"), "target": .string("zh-Hant")]))
        #expect(throws: AppleFailure.conflict) {
            try SystemTranslationEngine.checked(response, text: selected, pair: other)
        }
    }

    @Test func expiredWindowNeverStartsSystemUI() async throws {
        let languages = try AppleTranslationPair(.object(pair))
        let request = call("download", try await grant(), input: pair, expires: .distantPast)
        let window = AppleTranslationWindow(pair: languages, request: request, mode: .download)
        await #expect(throws: AppleFailure.timeout) { try await window.run() }
        #expect(!window.started && !window.prepared)
        window.cancel()
        window.cancel()
    }
}
