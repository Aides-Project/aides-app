import AidesCore
import AidesExecution
import Foundation
import Vapor

extension LocalModelLibrary {
    func withModel<Result: Sendable>(
        _ profile: ModelProfile, perform: @escaping @Sendable (MLXModelLocation) async throws -> Result
    ) async throws -> Result {
        guard profile.supportsLocalFiles else {
            throw StorageError(profile.needsMLXReplacement ? LocalModelMigration.required : "The MLX model is unavailable.")
        }
        return try await withInstalled(variantID: profile.model) { directory, variant in
            let location = MLXModelLocation(
                modelID: variant.id, directory: directory, supportsImages: variant.acceptsImages,
                weightBytes: variant.sizeBytes,
                contextLength: min(profile.contextLength ?? variant.defaultContextLength, variant.contextLength),
                keepLoaded: await self.reviewer.retains(variant.id)
            )
            return try await perform(location)
        }
    }
}

extension AidesService {
    func configureLocalModel(_ input: LocalModelProfileChange, deviceID: UUID) async throws -> AppState {
        let snapshot = await store.snapshot()
        try snapshot.requirePairedDevice(deviceID)
        guard let profile = snapshot.app.models.first(where: { $0.id == input.id && $0.supportsLocalFiles }),
              let variant = await localModels.variant(for: profile.model) else {
            throw Abort(.notFound, reason: "The MLX model is unavailable.")
        }
        if let limit = input.contextLength, !(512...variant.contextLength).contains(limit) {
            throw Abort(.badRequest, reason: "The requested context length is outside this model’s supported range.")
        }
        if input.contextLength != nil || input.useDefaultContext == true {
            var proposed = profile
            proposed.contextLength = input.useDefaultContext == true ? nil : input.contextLength
            do {
                try await localModels.withModel(proposed) { try await MLXRuntime.shared.checkMemory(for: $0) }
            } catch let error as MLXRuntimeError {
                throw Abort(.badRequest, reason: error.localizedDescription)
            }
        }
        let result = try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.app.models.firstIndex(where: { $0.id == input.id && $0.supportsLocalFiles }) else {
                throw Abort(.notFound, reason: "The MLX model is unavailable.")
            }
            guard state.app.models[index].model == profile.model,
                  state.app.models[index].contextLength == profile.contextLength else {
                throw Abort(.conflict, reason: "The model changed. Refresh before saving.")
            }
            if input.useDefaultContext == true { state.app.models[index].contextLength = nil }
            else if let limit = input.contextLength { state.app.models[index].contextLength = limit }
        }
        return result
    }
}

struct LocalModelProfileChange: Decodable {
    let id: UUID
    let contextLength: Int?
    let useDefaultContext: Bool?
}
