import AidesCore
@testable import AidesExecution
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

actor ReviewTestRuntime: ReviewerRuntime {
    var selected: String?
    var loaded: [String] = []
    private let memoryFailure: Bool
    init(memoryFailure: Bool = false) { self.memoryFailure = memoryFailure }
    func retainOnlyResidentModel(modelID: String?) {
        selected = modelID
        loaded.removeAll { $0 != modelID }
    }
    func warm(_ location: MLXModelLocation) async throws {
        guard !memoryFailure else { throw MLXRuntimeError.insufficientMemory }
        try Task.checkCancellation()
        guard selected == location.modelID, location.keepLoaded, location.contextLength == 2304 else {
            throw MLXRuntimeError.unavailable
        }
        loaded = [location.modelID]
    }
    func hasLoaded(modelID: String) -> Bool { loaded.contains(modelID) }
    func evict() { loaded.removeAll() }
}

/// Tiny verified config files and a test runtime. No network or weights.
struct ReviewTestLibrary {
    let library: LocalModelLibrary
    let runtime: ReviewTestRuntime
    let cache: URL

    init(root: URL, store: StateStore<ServerState>, memoryFailure: Bool = false) async throws {
        cache = root.appending(path: "fixture-models")
        runtime = ReviewTestRuntime(memoryFailure: memoryFailure)
        let config = Data(#"{"model_type":"qwen2","label":"foo","quantization":{"bits":4}}"#.utf8)
        let digest = SHA256.hash(data: config).map { String(format: "%02x", $0) }.joined()
        var artifacts: [String: LocalModelArtifact] = [:]
        for model in OperationReviewerModel.allCases {
            let variant = model.rawValue
            let folder = cache.appending(path: variant)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let revision = try #require(LocalModelCatalog.artifacts[variant]?.revision)
            try config.write(to: folder.appending(path: "config.json"))
            try Data(revision.utf8).write(to: folder.appending(path: ".aides-ready"))
            artifacts[variant] = LocalModelArtifact(id: variant, modelName: model.name, repository: "test",
                revision: revision, architecture: "qwen2", quantizationBits: 4, acceptsImages: false,
                contextLength: 8192, memoryBytes: nil, files: [.init("config.json", Int64(config.count), digest)])
        }
        library = LocalModelLibrary(directory: cache, store: store, artifacts: artifacts,
            reviewer: ReviewerResidency(runtime: runtime), transfer: { _, _, _, _ in throw CancellationError() })
        try await library.restoreProfiles()
    }

    func apply(_ selection: OperationReviewerSelection, revision: Int) async throws -> OperationReviewerStatus.State {
        await library.reviewer.apply(selection, at: revision, library: library)
        for _ in 0..<200 {
            let state = await library.reviewer.state(for: selection)
            if state != .loading { return state }
            try await Task.sleep(for: .milliseconds(5))
        }
        return .loading
    }
}

struct ReviewerResidencyTests {
    @Test func switchEvictionAndDisableRespectSelectionGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try StateStore(directory: root.appending(path: "workspace"), defaultState: ServerState())
        let fixture = try await ReviewTestLibrary(root: root, store: store)
        let first = OperationReviewerSelection(model: .qwen9B)
        let second = OperationReviewerSelection(model: .qwen4B)
        #expect(await fixture.runtime.loaded.isEmpty)
        #expect(try await fixture.apply(first, revision: 1) == .ready)
        #expect(try await fixture.apply(second, revision: 2) == .ready)
        await fixture.library.reviewer.apply(first, at: 1, library: fixture.library)
        #expect(await fixture.runtime.loaded == [second.model.rawValue])
        await fixture.runtime.evict()
        #expect(await fixture.library.reviewer.state(for: second) == .unavailable)
        await fixture.library.reviewer.apply(nil, at: 3, library: fixture.library)
        #expect(await fixture.runtime.selected == nil)
        #expect(await fixture.library.reviewer.state(for: nil) == .disabled)
    }

    @Test func memoryFailureCannotSilentlySelectASmallerVariant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try StateStore(directory: root.appending(path: "workspace"), defaultState: ServerState())
        let fixture = try await ReviewTestLibrary(root: root, store: store, memoryFailure: true)
        let choice = OperationReviewerSelection(model: .qwen9B)
        #expect(try await fixture.apply(choice, revision: 1) == .insufficientMemory)
        #expect(await fixture.runtime.selected == choice.model.rawValue)
        #expect(await fixture.runtime.loaded.isEmpty)
    }

    @Test func equalLengthTamperingFailsBeforeWarmUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try StateStore(directory: root.appending(path: "workspace"), defaultState: ServerState())
        let fixture = try await ReviewTestLibrary(root: root, store: store)
        let choice = OperationReviewerSelection(model: .qwen4B)
        let config = fixture.cache.appending(path: choice.model.rawValue).appending(path: "config.json")
        let bytes = try String(contentsOf: config, encoding: .utf8)
        try Data(bytes.replacingOccurrences(of: "foo", with: "bar").utf8).write(to: config)
        #expect(try await fixture.apply(choice, revision: 1) == .unavailable)
        #expect(await fixture.runtime.loaded.isEmpty)
    }

    @Test func disabledByDefaultAndRestartRetainsMissingSelectionWithoutDownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: service.host.createInvite(), name: "Fixture").deviceID
        let status = try await service.reviewerStatus(device: device)
        #expect(status.state == .disabled && status.variants.count == 2)
        let enable = OperationReviewerChange(action: .enable, model: .qwen9B, expectedID: nil)
        await #expect(throws: (any Error).self) { try await service.configureReviewer(enable, device: device) }
        let saved = OperationReviewerSelection(model: .qwen4B)
        var empty = ServerState()
        empty.operationReviewer = saved
        #expect(empty.containsUserData(ignoringLocalDevice: nil))
        try await service.store.update { state in
            state.operationReviewer = saved
            state.revise()
        }
        let reopened = try await AidesService(host: host)
        var current = try await reopened.reviewerStatus(device: device)
        for _ in 0..<100 where current.state == .loading {
            try await Task.sleep(for: .milliseconds(10))
            current = try await reopened.reviewerStatus(device: device)
        }
        #expect(current.selection == saved && current.state == .missing)
        #expect(await reopened.localModels.inventory().isEmpty)
        let reset = OperationReviewerChange(action: .disable, model: nil, expectedID: saved.id)
        let disabled = try await reopened.configureReviewer(reset, device: device)
        #expect(disabled.state == .disabled)
        await #expect(throws: (any Error).self) { try await reopened.configureReviewer(reset, device: device) }
    }
}
