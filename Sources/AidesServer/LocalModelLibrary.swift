import AidesCore
import AidesExecution
import Foundation
import Vapor

actor LocalModelLibrary {
    private struct Receipt: Codable, Sendable {
        var status: LocalModelInstallStatus
        var downloadedBytes: Int64 = 0
        var error: String?
    }

    private struct Operation {
        let id: UUID
        let deviceID: UUID
        let task: Task<Void, Never>
        var publishing = false
    }

    nonisolated let reviewer: ReviewerResidency
    private let directory: URL
    private let store: StateStore<ServerState>
    private let artifacts: [String: LocalModelArtifact]
    private let transfer: LocalModelDownload.Transfer
    private var receipts: [String: Receipt] = [:]
    private var operations: [String: Operation] = [:]
    private var installed: Set<String> = []
    private var leases: [String: Int] = [:]
    private var deleting: Set<String> = []

    init(
        directory: URL, store: StateStore<ServerState>,
        artifacts: [String: LocalModelArtifact] = LocalModelCatalog.artifacts,
        reviewer: ReviewerResidency = ReviewerResidency(),
        transfer: @escaping LocalModelDownload.Transfer = LocalModelDownload.fetch
    ) {
        self.reviewer = reviewer
        self.directory = directory
        self.store = store
        self.artifacts = artifacts
        self.transfer = transfer
    }

    private var receiptFile: URL { directory.appending(path: "download-status.json") }

    func restoreProfiles() async throws {
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
            for name in names where Self.isScratchFolder(name) {
                try? fm.removeItem(at: directory.appending(path: name))
            }
        }
        let saved = (try? JSONDecoder().decode([String: Receipt].self, from: Data(contentsOf: receiptFile))) ?? [:]
        installed = Set(artifacts.values.filter {
            LocalModelDownload.isComplete($0, in: weights($0.variant.id))
        }.map(\.variant.id))
        receipts = saved.filter { artifacts[$0.key] != nil && !installed.contains($0.key) && $0.value.status != .downloaded }
        for id in receipts.keys where receipts[id]?.status == .downloading {
            receipts[id]?.status = .failed
            receipts[id]?.error = "The server restarted during this download. You can retry it."
        }
        if !saved.isEmpty { try persistReceipts() }
        let available = artifacts.filter { installed.contains($0.key) }
        let snapshot = await store.snapshot()
        let missing = snapshot.app.models.contains { $0.kind == .mlx && $0.downloadAvailable == true && available[$0.model] == nil }
        let newlyAvailable = available.keys.contains { id in
            !snapshot.app.models.contains { $0.kind == .mlx && $0.model == id && $0.downloadAvailable == true }
        }
        guard missing || newlyAvailable else { return }
        try await store.update { state in
            for index in state.app.models.indices where state.app.models[index].kind == .mlx {
                state.app.models[index].downloadAvailable = available[state.app.models[index].model] != nil
            }
            for artifact in available.values.sorted(by: { $0.variant.id < $1.variant.id }) {
                Self.register(artifact, in: &state)
            }
            state.revise()
        }
    }

    func inventory() async -> [LocalModelInstallation] {
        let state = await store.snapshot()
        return artifacts.values.sorted(by: { $0.variant.id < $1.variant.id }).compactMap { artifact in
            let id = artifact.variant.id
            if installed.contains(id) && !deleting.contains(id) {
                return LocalModelInstallation(
                    variant: artifact.variant, modelName: artifact.modelName, status: .downloaded,
                    downloadedBytes: artifact.variant.sizeBytes, references: Self.references(to: id, in: state)
                )
            }
            guard let receipt = receipts[id] else { return nil }
            return LocalModelInstallation(
                variant: artifact.variant, modelName: artifact.modelName, status: receipt.status,
                downloadedBytes: receipt.downloadedBytes, error: receipt.error
            )
        }
    }

    func variant(for variantID: String) -> LocalModelVariant? { artifacts[variantID]?.variant }

    func isAvailable(_ variantID: String) -> Bool { installed.contains(variantID) && !deleting.contains(variantID) }

    func withInstalled<Result: Sendable>(
        variantID: String, perform: @Sendable (URL, LocalModelVariant) async throws -> Result
    ) async throws -> Result {
        let artifact = try model(variantID)
        let location = weights(variantID)
        guard isAvailable(variantID), LocalModelDownload.isComplete(artifact, in: location) else {
            throw Abort(.conflict, reason: "Download this model on the server before using it.")
        }
        leases[variantID, default: 0] += 1
        defer {
            if leases[variantID] == 1 { leases.removeValue(forKey: variantID) }
            else { leases[variantID, default: 1] -= 1 }
        }
        return try await perform(location, artifact.variant)
    }

    func warmReviewer(_ selected: OperationReviewerModel, runtime: any ReviewerRuntime) async throws {
        let artifact = try model(selected.rawValue)
        try await withInstalled(variantID: selected.rawValue) { directory, variant in
            // Startup checks size for ordinary models. A policy model must also
            // pass the pinned digest check before every new residency period.
            try LocalModelDownload.verifyReviewer(artifact, in: directory)
            let location = MLXModelLocation(modelID: variant.id, directory: directory, supportsImages: variant.acceptsImages,
                weightBytes: variant.sizeBytes, contextLength: OperationReviewRules.inputTokens + OperationReviewRules.outputTokens,
                keepLoaded: true)
            try await runtime.warm(location)
        }
    }

    func startDownload(_ variantID: String, deviceID: UUID) async throws {
        try await store.snapshot().requirePairedDevice(deviceID)
        let artifact = try model(variantID)
        guard !deleting.contains(variantID) else { throw Self.busy }
        guard operations[variantID] == nil, !installed.contains(variantID) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let first = receipts.updateValue(Receipt(status: .downloading), forKey: variantID)
        do { try persistReceipts() }
        catch {
            receipts[variantID] = first
            throw error
        }
        let id = UUID()
        let stage = directory.appending(path: ".aides-stage-\(id.uuidString)", directoryHint: .isDirectory)
        let transfer = self.transfer
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { try? FileManager.default.removeItem(at: stage) }
            do {
                try await LocalModelDownload.stage(artifact, in: stage, using: { source, file, destination, progress in
                    try await self.store.snapshot().requirePairedDevice(deviceID)
                    try await transfer(source, file, destination, progress)
                }) { bytes in
                    Task { await self.track(bytes, variantID: variantID, operationID: id) }
                }
                try Task.checkCancellation()
                try await self.publish(artifact, operationID: id, stagedAt: stage)
            } catch {
                await self.fail(variantID, operationID: id, error: error, cancelled: Task.isCancelled)
            }
        }
        operations[variantID] = Operation(id: id, deviceID: deviceID, task: task)
    }

    func cancelDownloads(deviceID: UUID) {
        for operation in operations.values where operation.deviceID == deviceID {
            operation.task.cancel()
        }
    }

    func cancel(_ variantID: String, deviceID: UUID) async throws {
        try await store.snapshot().requirePairedDevice(deviceID)
        _ = try model(variantID)
        guard let operation = operations[variantID] else {
            throw Abort(.conflict, reason: "This model isn't downloading.")
        }
        guard !operation.publishing else { throw Self.busy }
        operation.task.cancel()
        await operation.task.value
    }

    func delete(_ variantID: String, deviceID: UUID, unload: @Sendable (String) async throws -> Void) async throws {
        _ = try model(variantID)
        guard operations[variantID] == nil, leases[variantID] == nil, !deleting.contains(variantID) else { throw Self.busy }
        deleting.insert(variantID)
        defer { deleting.remove(variantID) }
        let previous = try await store.update { state -> [UUID] in
            try state.requirePairedDevice(deviceID)
            let references = Self.references(to: variantID, in: state)
            guard references.isEmpty else {
                throw Abort(.conflict, reason: "This model is in use by: \(references.map(Self.referenceLabel).joined(separator: ", ")).")
            }
            var changed: [UUID] = []
            for index in state.app.models.indices where state.app.models[index].kind == .mlx && state.app.models[index].model == variantID {
                guard state.app.models[index].downloadAvailable == true else { continue }
                changed.append(state.app.models[index].id)
                state.app.models[index].downloadAvailable = false
            }
            if !changed.isEmpty { state.revise() }
            return changed
        }
        do {
            try await unload(variantID)
            let location = weights(variantID)
            try await store.inspect { state, _ in
                try state.requirePairedDevice(deviceID)
                try self.moveAside(location)
            }
        } catch {
            if !previous.isEmpty {
                try await store.update { state in
                    for index in state.app.models.indices where previous.contains(state.app.models[index].id) {
                        state.app.models[index].downloadAvailable = true
                    }
                    state.revise()
                }
            }
            throw error
        }
        installed.remove(variantID)
        receipts.removeValue(forKey: variantID)
        if FileManager.default.fileExists(atPath: directory.path) { try persistReceipts() }
    }

    private static var busy: Abort { Abort(.conflict, reason: "This model is busy. Try again after it finishes.") }

    private func model(_ id: String) throws -> LocalModelArtifact {
        guard let artifact = artifacts[id] else { throw Abort(.notFound, reason: "Unknown local model.") }
        return artifact
    }

    private func weights(_ id: String) -> URL { directory.appending(path: id, directoryHint: .isDirectory) }

    private func track(_ bytes: Int64, variantID: String, operationID: UUID) {
        guard operations[variantID]?.id == operationID, let artifact = artifacts[variantID],
              let current = receipts[variantID]?.downloadedBytes else { return }
        receipts[variantID]?.downloadedBytes = max(current, min(bytes, artifact.variant.sizeBytes))
    }

    private func publish(_ artifact: LocalModelArtifact, operationID: UUID, stagedAt stage: URL) async throws {
        let id = artifact.variant.id
        try Task.checkCancellation()
        guard let operation = operations[id], operation.id == operationID else { return }
        operations[id]?.publishing = true
        let destination = weights(id)
        let deviceID = operation.deviceID
        do {
            try await store.update { state in
                try state.requirePairedDevice(deviceID)
                try Task.checkCancellation()
                try self.moveAside(destination)
                try FileManager.default.moveItem(at: stage, to: destination)
                Self.register(artifact, in: &state)
                state.revise()
            }
        } catch {
            if !FileManager.default.fileExists(atPath: stage.path) { try moveAside(destination) }
            throw error
        }
        installed.insert(id)
        receipts.removeValue(forKey: id)
        operations.removeValue(forKey: id)
        try? persistReceipts()
    }

    private func fail(_ id: String, operationID: UUID, error: Error, cancelled: Bool) {
        guard operations[id]?.id == operationID else { return }
        operations.removeValue(forKey: id)
        if cancelled || error is CancellationError {
            receipts[id] = Receipt(status: .cancelled)
        } else {
            let reason = (error as? LocalModelDownloadError)?.localizedDescription ??
                "Could not finish installing the model on the server. Try again."
            receipts[id] = Receipt(status: .failed, error: reason)
        }
        try? persistReceipts()
    }

    private func persistReceipts() throws {
        let data = try JSONEncoder().encode(receipts)
        try data.write(to: receiptFile, options: .atomic)
    }

    private nonisolated func moveAside(_ location: URL) throws {
        let fm = FileManager.default
        let trash = directory.appending(path: ".aides-trash-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fm.moveItem(at: location, to: trash)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
        try? fm.removeItem(at: trash)
    }

    private static func isScratchFolder(_ name: String) -> Bool {
        [".aides-stage-", ".aides-trash-"].contains { prefix in
            name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    private static func register(_ artifact: LocalModelArtifact, in state: inout ServerState) {
        let variant = artifact.variant
        if let index = state.app.models.firstIndex(where: { $0.kind == .mlx && $0.model == variant.id }) {
            state.app.models[index].downloadAvailable = true
            state.app.models[index].supportsVision = variant.acceptsImages
        } else {
            state.app.models.append(ModelProfile(
                name: "\(artifact.modelName) · \(variant.name)", kind: .mlx, endpoint: "", model: variant.id,
                supportsVision: variant.acceptsImages, downloadAvailable: true
            ))
        }
    }

    private static func references(to variantID: String, in state: ServerState) -> [LocalModelReference] {
        let ids = Set(state.app.models.filter { $0.kind == .mlx && $0.model == variantID }.map(\.id))
        guard !ids.isEmpty else { return [] }
        func matches(_ id: UUID?) -> Bool { id.map(ids.contains) == true }
        var references: [LocalModelReference] = []
        if matches(state.app.settings.defaultModelID) { references.append(LocalModelReference(.automation)) }
        if matches(state.app.settings.reviewModelID) || state.operationReviewer?.model.rawValue == variantID {
            references.append(LocalModelReference(.review))
        }
        references += state.app.chats.filter { $0.archivedAt == nil && matches($0.modelID) }
            .map { LocalModelReference(.chat, title: $0.title) }
        references += state.runs.filter { !$0.status.isTerminal && matches($0.modelID) }
            .map { run in LocalModelReference(.task, title: state.app.chats.first { $0.id == run.chatID }?.title ?? "Reply") }
        var seen: Set<LocalModelReference> = []
        return references.filter { seen.insert($0).inserted }
    }

    private static func referenceLabel(_ reference: LocalModelReference) -> String {
        switch reference.kind {
        case .automation: "Default local chat model"
        case .review: "Local review"
        case .chat, .task, .schedule, .computer: reference.title ?? reference.kind.rawValue
        }
    }
}
