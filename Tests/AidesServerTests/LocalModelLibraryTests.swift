import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct LocalModelLibraryTests {
    @Test func curatedSearchIsPaginatedAndGroupsQuantizations() {
        let first = LocalModelCatalog.page(query: "", page: 1)
        #expect(first.models.count == 2)
        #expect(first.nextPage == 2)
        #expect(first.models.first?.variants.count == 2)
        #expect(first.models.first?.variants.allSatisfy { $0.defaultContextLength == 32_768 } == true)
        let second = LocalModelCatalog.page(query: "", page: 2)
        #expect(second.models.map(\.id) == ["qwen4-35b-a3b", "qwen3.5-9b"])
        #expect(second.models.first?.variants.first?.defaultContextLength == 65_536)
        #expect(second.models.first?.variants.first?.contextLength == 131_072)
        #expect(second.nextPage == 3)
        let third = LocalModelCatalog.page(query: "", page: 3)
        #expect(third.models.map(\.id) == ["qwen3.5-4b"])
        #expect(third.nextPage == nil)
        #expect(LocalModelCatalog.page(query: "SmolVLM", page: 1).models.isEmpty)
        #expect(LocalModelCatalog.page(query: "qwen4 35b", page: 1).models.first?.id == "qwen4-35b-a3b")
        #expect(LocalModelCatalog.page(query: "", page: Int.max).models.isEmpty)
    }

    @Test func reviewerArtifactsArePinnedAndIncludeTheTemplateAndEveryShard() throws {
        let pinned: [(String, String, Int64, Int)] = [
            ("qwen3.5-9b-4bit", "8b2b98c00a6b4d291155e4890773ca8f769aee53", 5_977_071_067, 2),
            ("qwen3.5-4b-4bit", "0e7ffd5c629ef7719d4cbc04069232580bfa9d9c", 3_061_129_077, 1)
        ]
        for (id, revision, bytes, count) in pinned {
            let item = try #require(LocalModelCatalog.artifacts[id])
            #expect(item.revision == revision && item.variant.sizeBytes == bytes)
            #expect(item.architecture == "qwen3_5" && item.quantizationBits == 4)
            let weights = item.files.filter { $0.name.hasSuffix(".safetensors") }
            #expect(weights.count == count && weights.allSatisfy { $0.digest.count == 64 })
            let template = try #require(item.files.first { $0.name == "chat_template.jinja" })
            #expect(template.digest == "a585dec894e63da457d9440ec6aa7caa16d20860")
            #expect(item.files.allSatisfy { item.source(for: $0).absoluteString.contains("/resolve/" + revision + "/") })
        }
    }

    @Test func failedAndCancelledFilesNeverBecomeSelectable() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let failed = fixture.library { _, _, destination, _ in try Data("wrong file".utf8).write(to: destination) }
        try await failed.startDownload(fixture.variant, deviceID: fixture.actor.id)
        try await waitFor(.failed, in: failed)
        #expect(await fixture.store.snapshot().app.models.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.weights.path))

        let retry = fixture.library { _, _, _, _ in try await Task.sleep(for: .seconds(60)) }
        try await retry.restoreProfiles()
        #expect(await retry.inventory().first?.status == .failed)
        try await retry.startDownload(fixture.variant, deviceID: fixture.actor.id)
        try await retry.cancel(fixture.variant, deviceID: fixture.actor.id)
        #expect(await retry.inventory().first?.status == .cancelled)
        #expect(await fixture.store.snapshot().app.models.isEmpty)
    }

    @Test func verifiedWeightsSurviveWorkspaceReplacementAndOnlyActiveReferencesBlockDeletion() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let library = fixture.library()
        try await library.startDownload(fixture.variant, deviceID: fixture.actor.id)
        try await waitFor(.downloaded, in: library)
        let firstSnapshot = await fixture.store.snapshot()
        let profile = try #require(firstSnapshot.app.models.first)
        #expect(profile.canRun)
        #expect(profile.contextLength == nil)
        #expect(await library.variant(for: fixture.variant)?.defaultContextLength == 8_192)
        // A stale explicit setting must not bypass the live artifact's limit.
        // Only inspect the synthetic location, without loading or running it.
        for (selection, expected) in [(nil as Int?, 8_192), (4_096, 4_096), (32_768, 8_192)] {
            var saved = profile
            saved.contextLength = selection
            let actual = try await library.withModel(saved) { location in location.contextLength }
            #expect(actual == expected)
            #expect(saved.contextLength == selection)
        }
        try await fixture.store.update { state in
            state.app.settings.defaultModelID = profile.id
            var chat = Chat(title: "Finished with the fixture", role: .task)
            let input = Message("Question", role: .user)
            var run = Run(chatID: chat.id, input: input, modelID: profile.id)
            run.status = .completed
            chat.messages = [input, Message("Answer", role: .assistant, id: run.id)]
            state.app.chats.append(chat)
            state.runs.append(run)
        }

        let anotherStore = try StateStore(directory: fixture.root.appending(path: "other-workspace"), defaultState: ServerState())
        let otherWorkspace = fixture.library(store: anotherStore)
        try await otherWorkspace.restoreProfiles()
        let otherSnapshot = await anotherStore.snapshot()
        #expect(otherSnapshot.app.models.first?.canRun == true)
        #expect(otherSnapshot.app.settings.defaultModelID == nil)
        #expect(otherSnapshot.runs.isEmpty)
        #expect(await library.inventory().first?.references == [LocalModelReference(.automation)])
        do {
            try await library.delete(fixture.variant, deviceID: fixture.actor.id) { _ in }
            Issue.record("Deleting a model assigned to automation should fail.")
        } catch let abort as Abort {
            #expect(abort.status == .conflict)
            #expect(abort.reason.contains("Default local chat model"))
        }
        #expect(FileManager.default.fileExists(atPath: fixture.weights.path))

        try await fixture.store.update { $0.app.settings.defaultModelID = nil }
        try await library.delete(fixture.variant, deviceID: fixture.actor.id) { _ in }
        let history = await fixture.store.snapshot()
        #expect(history.runs.first?.modelID == profile.id)
        #expect(history.app.models.first?.id == profile.id)
        #expect(history.app.models.first?.canRun == false)
        #expect(!FileManager.default.fileExists(atPath: fixture.weights.path))
    }

    @Test func activeInferenceLeaseBlocksDeletion() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let library = fixture.library()
        try await library.startDownload(fixture.variant, deviceID: fixture.actor.id)
        try await waitFor(.downloaded, in: library)
        let ready = AsyncStream<Void>.makeStream()
        let running = Task {
            try await library.withInstalled(variantID: fixture.variant) { _, _ in
                ready.continuation.yield()
                try await Task.sleep(for: .seconds(60))
            }
        }
        defer { running.cancel() }
        var iterator = ready.stream.makeAsyncIterator()
        _ = await iterator.next()
        do {
            try await library.delete(fixture.variant, deviceID: fixture.actor.id) { _ in }
            Issue.record("Deleting weights used by inference should fail.")
        } catch let abort as Abort {
            #expect(abort.status == .conflict)
        }
        running.cancel()
        _ = await running.result
        try await library.delete(fixture.variant, deviceID: fixture.actor.id) { _ in }
        #expect(!FileManager.default.fileExists(atPath: fixture.weights.path))
    }

    private func waitFor(_ status: LocalModelInstallStatus, in library: LocalModelLibrary) async throws {
        for _ in 0..<100 {
            if await library.inventory().first?.status == status { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Model status did not reach \(status.rawValue).")
    }

    private struct Fixture: Sendable {
        let root: URL
        let store: StateStore<ServerState>
        let variant = "fixture-4bit"
        let config = Data(#"{"model_type":"qwen2","quantization":{"bits":4}}"#.utf8)
        var cache: URL { root.appending(path: "model-cache") }
        var weights: URL { cache.appending(path: variant) }

        let actor = PairedDevice(name: "Client")

        init() async throws {
            root = FileManager.default.temporaryDirectory.appending(path: "aides-local-model-tests-\(UUID())")
            store = try StateStore(directory: root.appending(path: "workspace"), defaultState: ServerState())
            try await store.update { [actor] in $0.app.devices.append(actor) }
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func library(store selectedStore: StateStore<ServerState>? = nil) -> LocalModelLibrary {
            let config = self.config
            return library(store: selectedStore) { _, _, destination, progress in
                try config.write(to: destination)
                progress(Int64(config.count))
            }
        }

        func library(
            store selectedStore: StateStore<ServerState>? = nil,
            transfer: @escaping LocalModelDownload.Transfer
        ) -> LocalModelLibrary {
            let digest = SHA256.hash(data: config).map { String(format: "%02x", $0) }.joined()
            let artifact = LocalModelArtifact(
                id: variant, modelName: "Fixture", repository: "test/fixture-4bit", revision: "test",
                architecture: "qwen2", quantizationBits: 4, acceptsImages: false, contextLength: 8192,
                memoryBytes: nil, files: [.init("config.json", Int64(config.count), digest)]
            )
            return LocalModelLibrary(directory: cache, store: selectedStore ?? store, artifacts: [variant: artifact], transfer: transfer)
        }
    }
}

extension LocalModelLibraryTests {
    @Test func revocationDuringDownloadCannotPublishAndDuringUnloadPreservesWeights() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let other = PairedDevice(name: "Second client")
        try await fixture.store.update { $0.app.devices.append(other) }
        let removeActor: @Sendable () async throws -> Void = {
            try await fixture.store.update { $0.app.devices.removeAll { $0.id == fixture.actor.id } }
        }
        let blocked = fixture.library { _, _, destination, _ in
            try fixture.config.write(to: destination)
            try await removeActor()
        }
        try await blocked.startDownload(fixture.variant, deviceID: fixture.actor.id)
        try await waitFor(.failed, in: blocked)
        #expect(await fixture.store.snapshot().app.models.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.weights.path))
        let library = fixture.library()
        await #expect(throws: Abort.self) {
            try await library.startDownload(fixture.variant, deviceID: fixture.actor.id)
        }
        try await library.startDownload(fixture.variant, deviceID: other.id)
        try await waitFor(.downloaded, in: library)
        try await fixture.store.update { $0.app.devices.append(fixture.actor) }
        await #expect(throws: Abort.self) {
            try await library.delete(fixture.variant, deviceID: fixture.actor.id) { _ in try await removeActor() }
        }
        #expect(await fixture.store.snapshot().app.models.first?.canRun == true)
        #expect(FileManager.default.fileExists(atPath: fixture.weights.path))
        try await library.delete(fixture.variant, deviceID: other.id) { _ in }
        #expect(!FileManager.default.fileExists(atPath: fixture.weights.path))
    }

    @Test func onlyPairedClientsCanCancelAndRevocationStopsOwnedDownloads() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let other = PairedDevice(name: "Second client")
        try await fixture.store.update { $0.app.devices.append(other) }
        let library = fixture.library { _, _, _, _ in try await Task.sleep(for: .seconds(60)) }
        try await library.startDownload(fixture.variant, deviceID: fixture.actor.id)
        await #expect(throws: Abort.self) { try await library.cancel(fixture.variant, deviceID: UUID()) }
        await library.cancelDownloads(deviceID: other.id)
        #expect(await library.inventory().first?.status == .downloading)
        try await library.cancel(fixture.variant, deviceID: other.id)
        #expect(await library.inventory().first?.status == .cancelled)
        try await library.startDownload(fixture.variant, deviceID: other.id)
        await library.cancelDownloads(deviceID: other.id)
        try await waitFor(.cancelled, in: library)
    }
}
