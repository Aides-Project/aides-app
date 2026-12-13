import AidesCore
import Foundation

public enum ModelProvider: String, Codable, Sendable {
    case stub
    case mlx
    case openAI
    case chatGPT
    case anthropic
    case xAI, gemini, deepSeek, qwen, miniMax

    public var isLocal: Bool {
        self == .stub || self == .mlx
    }
}

public struct ModelMessage: Codable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    public let role: Role
    public let text: String
    public let images: [Data]?
    public let localOnly: Bool?
    public let sourceMessageID: UUID?

    static let maximumImageBytes = 512 * 1_024

    public init(
        role: Role, text: String, images: [Data]? = nil, localOnly: Bool? = nil, sourceMessageID: UUID? = nil
    ) {
        self.role = role
        self.text = text
        self.images = images
        self.localOnly = localOnly
        self.sourceMessageID = sourceMessageID
    }
}

public struct ModelRequest: Sendable {
    public let provider: ModelProvider
    public let endpoint: URL
    public let model: String
    public let apiKey: String?
    private let legacySystem: String?
    private let legacyMessages: [ModelMessage]
    public let context: ModelContext?
    public var system: String? { context?.applicationInstructions ?? legacySystem }
    public var messages: [ModelMessage] {
        guard let context else { return legacyMessages }
        return context.history + [context.currentMessage]
    }
    static let maximumInputBytes = 1_048_576
    public let maxOutputTokens: Int
    public let cloudMethod: CloudConnectionMethod?
    public let localModel: MLXModelLocation?
    public let requiresCompleteOutput: Bool
    public let discardableHistoryCount: Int

    public init(
        provider: ModelProvider,
        endpoint: URL,
        model: String,
        apiKey: String? = nil,
        system: String? = nil,
        messages: [ModelMessage],
        maxOutputTokens: Int = 2_048,
        cloudMethod: CloudConnectionMethod? = nil,
        localModel: MLXModelLocation? = nil,
        requiresCompleteOutput: Bool = false,
        discardableHistoryCount: Int = 0,
        context: ModelContext? = nil
    ) {
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        legacySystem = system
        legacyMessages = messages
        self.context = context
        self.maxOutputTokens = maxOutputTokens
        self.cloudMethod = cloudMethod
        self.localModel = localModel
        self.requiresCompleteOutput = requiresCompleteOutput
        self.discardableHistoryCount = discardableHistoryCount
    }

    public init(
        provider: ModelProvider, endpoint: URL, model: String, apiKey: String? = nil, context: ModelContext,
        maxOutputTokens: Int = 2_048, cloudMethod: CloudConnectionMethod? = nil, localModel: MLXModelLocation? = nil,
        requiresCompleteOutput: Bool = false
    ) {
        self.init(provider: provider, endpoint: endpoint, model: model, apiKey: apiKey, messages: [],
                  maxOutputTokens: maxOutputTokens, cloudMethod: cloudMethod, localModel: localModel,
                  requiresCompleteOutput: requiresCompleteOutput, context: context)
    }

    func validate() throws {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.utf8.count <= 256,
              !messages.isEmpty,
              (1...131_072).contains(maxOutputTokens) else {
            throw ModelExecutionError.invalidConfiguration
        }
        if let cloudMethod, cloudMethod.executionProvider != provider {
            throw ModelExecutionError.invalidConfiguration
        }
        guard provider == .mlx
            ? localModel?.modelID == model && localModel?.directory.isFileURL == true && endpoint.isFileURL && apiKey == nil
            : localModel == nil else {
            throw ModelExecutionError.invalidConfiguration
        }

        if let context {
            guard legacyMessages.isEmpty, legacySystem == nil, context.currentMessage.role == .user,
                  (context.attachments.isEmpty && !context.localOnly) || provider.isLocal,
                  messages.allSatisfy({ $0.images?.isEmpty != false && ($0.localOnly != true || provider.isLocal) }) else {
                throw ModelExecutionError.invalidConfiguration
            }
            if !context.images.isEmpty {
                try validateImages(context.images, role: .user)
            }
            guard try context.inputBytes() <= Self.maximumInputBytes, messages.count <= 1_024 else {
                throw ModelExecutionError.inputLimit
            }
            return
        }

        // Bound allocation before encoding, including transcripts loaded from disk.
        var remaining = Self.maximumInputBytes - (system?.utf8.count ?? 0)
        guard remaining >= 0, messages.count <= 1_024 else {
            throw ModelExecutionError.inputLimit
        }
        for message in messages {
            guard message.localOnly != true || provider.isLocal else {
                throw ModelExecutionError.invalidConfiguration
            }
            remaining -= message.text.utf8.count
            if let images = message.images, !images.isEmpty {
                try validateImages(images, role: message.role)
                // Count the base64 expansion against the input budget.
                remaining -= ((images[0].count + 2) / 3) * 4
            }
            guard remaining >= 0 else { throw ModelExecutionError.inputLimit }
        }
    }

    private func validateImages(_ images: [Data], role: ModelMessage.Role) throws {
        guard provider == .mlx, localModel?.supportsImages == true, role == .user else {
            throw ModelExecutionError.invalidConfiguration
        }
        guard images.count == 1, let image = images.first, !image.isEmpty,
              image.count <= ModelMessage.maximumImageBytes else {
            throw ModelExecutionError.inputLimit
        }
    }

    func checkedAPIKey() throws -> String {
        guard let apiKey else { throw ModelExecutionError.invalidConfiguration }
        return try CloudCredential.checked(apiKey, for: cloudMethod)
    }

    public func usingLocalModel(_ location: MLXModelLocation) -> Self {
        Self(provider: provider, endpoint: endpoint, model: model, apiKey: apiKey, system: legacySystem,
             messages: legacyMessages, maxOutputTokens: maxOutputTokens, cloudMethod: cloudMethod, localModel: location,
             requiresCompleteOutput: requiresCompleteOutput, discardableHistoryCount: discardableHistoryCount, context: context)
    }
}

public struct ModelOutput: Sendable {
    public let text: String
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let networkBytes: Int

    public init(text: String, inputTokens: Int?, outputTokens: Int?, networkBytes: Int = 0) {
        self.text = text
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.networkBytes = networkBytes
    }
}

public enum ModelExecutionError: Error, Sendable, LocalizedError, Equatable {
    case invalidConfiguration
    case unauthorized
    case rateLimited
    case unavailable
    case unexpectedResponse
    case rejected
    case inputLimit
    case outputLimit

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "The model configuration is invalid."
        case .unauthorized:
            "The model provider rejected authentication."
        case .rateLimited:
            "The model provider's usage limit was reached."
        case .unavailable:
            "The model provider is unavailable. Try again later."
        case .unexpectedResponse:
            "The model provider returned an unexpected response."
        case .rejected:
            "The model provider rejected the request."
        case .inputLimit:
            "The model input exceeds the request size limit."
        case .outputLimit:
            "The model output exceeds the response size limit."
        }
    }
}
