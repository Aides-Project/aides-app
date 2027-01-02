import AidesCore
import Foundation
import Synchronization

/// This signal carries no prompt, generated text, reasoning or token value.
/// Only the request that installed the observer can extend its own idle timer.
package enum LocalGenerationProgress {
    @TaskLocal package static var observer: (@Sendable () -> Void)?
    package static func advanced() { observer?() }
}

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
    public let localOnly: Bool?
    public let sourceMessageID: UUID?

    public init(
        role: Role, text: String, localOnly: Bool? = nil, sourceMessageID: UUID? = nil
    ) {
        self.role = role
        self.text = text
        self.localOnly = localOnly
        self.sourceMessageID = sourceMessageID
    }
}

/// This per-offer header is created by the host, never parsed from a prompt
/// or provider output. Only a canvas creation may seed the local assistant.
package struct PresentationHeader: Sendable {
    package static let marker = "AIDES-PRESENTATION/"
    package let nonce = UUID().uuidString.lowercased()
    package init() {}
    package var line: String { Self.marker + "1 " + nonce }
    package var canvasPrefix: String { line + "\n" + #"{"summary":""# }
}

/// Owned by one local reply stream, never reused for its replacement.
package final class LocalReplyDraft: Sendable {
    private let retired = Mutex(false)
    package init() {}
    package var isSuperseded: Bool { retired.withLock { $0 } }
    package func supersede() { retired.withLock { $0 = true } }
}

/// A stopped local worker reported its usage. No text can be adopted.
package struct StoppedLocalDraft: Error {
    package let inputTokens: Int
    package let outputTokens: Int
    package let reachedLimit: Bool
}

extension CloudConnectionMethod {
    /// Routes with an optional numeric output field. Subscription requests
    /// have no such field and Anthropic Messages requires a numeric maximum.
    package var allowsDefaultOutputLimit: Bool {
        switch self {
        case .openAIKey, .xAIKey, .geminiKey, .deepSeekKey, .qwenKey, .qwenTokenPlan,
             .miniMaxKey, .miniMaxMPlan: true
        case .anthropicKey, .chatGPTSubscription: false
        }
    }
}

public struct ModelRequest: Sendable {
    public let provider: ModelProvider
    public let endpoint: URL
    public let model: String
    public let apiKey: String?
    public let context: ModelContext
    package static let maximumInputBytes = 1_048_576
    package static let maximumMessages = 1_024
    /// An ordinary fixed request keeps its original numeric bound. The
    /// server may choose a different policy only after checking admission.
    package enum GenerationBudget: Sendable, Equatable {
        case fixed
        case localWindow(Int)
        case providerDefault
        case subscriptionEvents
    }
    package var generationBudget: GenerationBudget = .fixed
    package var providerOutputLimit: Int? {
        generationBudget == .providerDefault ? nil : maxOutputTokens
    }
    /// For a local window this is the fitting reserve, not the generation
    /// ceiling. The latter requires the tokenizer's actual rendered input.
    public let maxOutputTokens: Int
    public let cloudMethod: CloudConnectionMethod?
    public let localModel: MLXModelLocation?
    public let requiresCompleteOutput: Bool
    public let greedyLocalDecoding: Bool
    let prefersDirectLocalResponse: Bool
    // A presentation is optional. Only this call's exact response header
    // can distinguish its fallback path from an unfinished plain answer.
    package var presentationFallbackHeader: String?
    package var allowsPresentationFallback: Bool { presentationFallbackHeader != nil }

    func matchesPresentationFrame(_ text: String) -> Bool {
        guard let header = presentationFallbackHeader else { return false }
        let response = text.drop(while: \.isWhitespace)
        guard let line = response.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }),
              response[..<line].utf8.elementsEqual(header.utf8) else { return false }
        return response[line...].drop(while: \.isWhitespace).first == "{"
    }

    package var localCanvasHeader: PresentationHeader?
    package var localDraft: LocalReplyDraft?
    // The host can settle a failed call even when its draft is not replaceable.
    // Direct inference callers retain their ordinary model/cancellation errors.
    package var recordsLocalFailureUsage = false
    // The provider can report usage for a rejected or incomplete response.
    // Pass only its receipt back to the dispatch that incurred the charge.
    package var recordRejectedUsage: (@Sendable (ModelOutput) async throws -> Void)?
    package var homePurpose: HomeInferencePurpose?
    // A research report must be a completed answer. Ordinary conversations
    // can still show the provider's refusal as a reply.
    package var rejectsProviderRefusal = false
    // Subscription tool turns currently have only the single-message
    // contract. Unnegotiated provider tools must never be flattened into it.
    package var requiresSingleToolMessage = false
    // Text planners also get one complete message. Older providers may omit
    // the item status when the enclosing response already says completed.
    package var requiresSingleDecision = false

    public init(
        provider: ModelProvider, endpoint: URL, model: String, apiKey: String? = nil, context: ModelContext,
        maxOutputTokens: Int = 2_048, cloudMethod: CloudConnectionMethod? = nil, localModel: MLXModelLocation? = nil,
        requiresCompleteOutput: Bool = false, greedyLocalDecoding: Bool = false,
        prefersDirectLocalResponse: Bool = false
    ) {
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.context = context
        self.maxOutputTokens = maxOutputTokens
        self.cloudMethod = cloudMethod
        self.localModel = localModel
        self.requiresCompleteOutput = requiresCompleteOutput
        self.greedyLocalDecoding = greedyLocalDecoding
        self.prefersDirectLocalResponse = prefersDirectLocalResponse
    }

    func validate() throws {
        switch generationBudget {
        case .fixed: break
        case .localWindow(let window):
            guard provider == .mlx, window > 0,
                  homePurpose == nil || (homePurpose == .conversation && window == localModel?.contextLength) else {
                throw ModelExecutionError.invalidConfiguration
            }
        case .providerDefault:
            guard cloudMethod?.allowsDefaultOutputLimit == true else {
                throw ModelExecutionError.invalidConfiguration
            }
        case .subscriptionEvents:
            guard provider == .chatGPT, cloudMethod == .chatGPTSubscription else {
                throw ModelExecutionError.invalidConfiguration
            }
        }
        if context.responseFunctions != nil {
            guard provider == .openAI, requiresCompleteOutput, rejectsProviderRefusal else {
                throw ModelExecutionError.invalidConfiguration
            }
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.utf8.count <= 256,
              context.currentMessage.role == .user,
              (1...131_072).contains(maxOutputTokens) else {
            throw ModelExecutionError.invalidConfiguration
        }
        if (greedyLocalDecoding || prefersDirectLocalResponse) && provider != .mlx { throw ModelExecutionError.invalidConfiguration }
        if let cloudMethod, cloudMethod.executionProvider != provider {
            throw ModelExecutionError.invalidConfiguration
        }
        if rejectsProviderRefusal && (provider == .stub || provider == .mlx) { throw ModelExecutionError.invalidConfiguration }
        guard provider == .mlx
            ? localModel?.modelID == model && localModel?.directory.isFileURL == true && endpoint.isFileURL && apiKey == nil
            : localModel == nil else {
            throw ModelExecutionError.invalidConfiguration
        }

        if let homePurpose {
            guard provider == .mlx, cloudMethod == nil, requiresCompleteOutput,
                  localDraft == nil, localCanvasHeader == nil, context.localOnly,
                  context.currentMessage.localOnly == true, context.attachments.isEmpty,
                  context.excerpts.isEmpty, context.userUpdates.isEmpty, context.preference == nil,
                  context.history.allSatisfy({ $0.localOnly == true }),
                  context.blocks.count <= homePurpose.evidenceLimit,
                  context.blocks.allSatisfy({ $0.kind == .reference && $0.offers == nil }),
                  homePurpose != .observation || (greedyLocalDecoding && context.history.isEmpty && context.blocks.count >= 2),
                  maxOutputTokens <= homePurpose.outputLimit else {
                throw ModelExecutionError.invalidConfiguration
            }
        }
        guard context.history.count < Self.maximumMessages else { throw ModelExecutionError.inputLimit }
        if !provider.isLocal {
            guard context.attachments.isEmpty, !context.localOnly, context.currentMessage.localOnly != true,
                  !context.history.contains(where: { $0.localOnly == true }) else {
                throw ModelExecutionError.invalidConfiguration
            }
        }
        if localCanvasHeader != nil {
            guard provider == .mlx, prefersDirectLocalResponse, context.attachments.isEmpty else {
                throw ModelExecutionError.invalidConfiguration
            }
        }
        // Never truncate a group to fit. The same snapshot limits apply at
        // submission and dispatch, including for a locally constructed request.
        if !context.images.isEmpty {
            guard provider == .mlx, localModel?.supportsImages == true else {
                throw ModelExecutionError.invalidConfiguration
            }
            do { try ChatFileAttachment.validate(context.attachments) }
            catch { throw ModelExecutionError.inputLimit }
        }
        let prefillBytes = localCanvasHeader?.canvasPrefix.utf8.count ?? 0
        guard try context.inputBytes() <= Self.maximumInputBytes - prefillBytes else { throw ModelExecutionError.inputLimit }
    }

    func checkedAPIKey() throws -> String {
        guard let apiKey else { throw ModelExecutionError.invalidConfiguration }
        return try CloudCredential.checked(apiKey, for: cloudMethod)
    }
}

public struct ModelOutput: Sendable {
    package var providerUsage: ProviderUsageDetails?
    package var functionCalls: [ResponseFunctionCall] = []
    // Single-step consumers must never execute a prefix of a batch.
    package var functionCall: ResponseFunctionCall? {
        get { functionCalls.count == 1 ? functionCalls[0] : nil }
        set { functionCalls = newValue.map { [$0] } ?? [] }
    }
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
