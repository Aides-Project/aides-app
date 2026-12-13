import AidesCore
import Foundation

extension CloudConnectionMethod {
    package var executionProvider: ModelProvider {
        switch self {
        case .openAIKey: .openAI
        case .chatGPTSubscription: .chatGPT
        case .xAIKey: .xAI
        case .anthropicKey: .anthropic
        case .geminiKey: .gemini
        case .deepSeekKey: .deepSeek
        case .qwenKey, .qwenTokenPlan: .qwen
        case .miniMaxKey, .miniMaxMPlan: .miniMax
        }
    }

    // Plan catalogues intentionally restrict the corresponding discovery result.
    // https://www.alibabacloud.com/help/en/model-studio/token-plan-personal-overview
    // https://www.alibabacloud.com/help/en/model-studio/token-plan-team-overview
    // https://platform.minimax.io/docs/m-plan/intro
    private static let qwenPlanTextModels: Set<String> = [
        "auto", "qwen4-max", "qwen3.8-max", "qwen3.8-flash", "qwen3.7-max", "qwen3.7-plus",
        "qwen3.6-plus", "qwen3.6-flash", "deepseek-v4.1-flash", "deepseek-v4.1-flash-1017",
        "deepseek-v4-pro", "deepseek-v4-pro-0813", "deepseek-v4-flash-0731", "kimi-k2.7-code",
        "kimi-k2.6", "kimi-k2.5", "glm-5.4", "glm-5.3", "glm-5.2", "glm-5.1", "glm-5", "minimax-m2.5"
    ]
    private static let miniMaxPlanTextModels: Set<String> = ["minimax-m4", "minimax-m3.1-flash"]

    func supportsTextModel(_ id: String) -> Bool {
        let id = id.lowercased()
        if self == .qwenTokenPlan { return Self.qwenPlanTextModels.contains(id) }
        if self == .miniMaxMPlan { return Self.miniMaxPlanTextModels.contains(id) }
        guard !["embedding", "moderation", "transcri", "realtime", "native-audio", "audio-preview",
                 "audio-", "-audio", "-tts", "-voice", "-image", "-video", "imagine", "-omni",
                 "search-preview", "computer-use", "deep-research", "multi-agent", "robotics"].contains(where: id.contains)
        else { return false }
        switch self {
        case .openAIKey:
            return id.hasPrefix("gpt-6") || id.hasPrefix("gpt-5") || id.hasPrefix("gpt-4.1") || id.hasPrefix("gpt-4o")
                || id.range(of: #"^o[1-9]"#, options: .regularExpression) != nil
        case .anthropicKey: return id.hasPrefix("claude-")
        case .xAIKey: return id.hasPrefix("grok-")
        case .geminiKey: return id.hasPrefix("gemini-")
        case .deepSeekKey: return id.hasPrefix("deepseek-")
        case .qwenKey:
            return id.hasPrefix("qwen") && !["-asr", "-mt", "-guard", "-rerank", "-seg"].contains(where: id.contains)
        case .miniMaxKey: return id.hasPrefix("minimax-m")
        case .qwenTokenPlan, .miniMaxMPlan, .chatGPTSubscription: return false
        }
    }
}

enum CloudCredential {
    static func checked(_ key: String, for method: CloudConnectionMethod?) throws -> String {
        guard !key.isEmpty, key.utf8.count <= 4_096,
              key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ModelExecutionError.invalidConfiguration
        }
        // MiniMax's inference host is shared by both billing methods. Refuse
        // a standard key in the subscription slot before sending any request.
        let prefix: String? = switch method {
        case .qwenKey: "sk-"
        case .qwenTokenPlan: "sk-sp-"
        case .miniMaxKey: "sk-api-"
        case .miniMaxMPlan: "sk-cp-"
        default: nil
        }
        if let prefix, (!key.hasPrefix(prefix) || key.count <= prefix.count) {
            throw ModelExecutionError.unauthorized
        }
        if method == .qwenKey, key.hasPrefix("sk-sp-") { throw ModelExecutionError.unauthorized }
        return key
    }
}

extension ModelClient {
    /// Fetches discovery metadata with no model invocation. Quota exhaustion
    /// and errors stay attached to the selected credential, with no fallbacks.
    public func discoverModels(for method: CloudConnectionMethod, apiKey: String) async throws -> [CloudModel] {
        guard method != .chatGPTSubscription, let base = URL(string: method.endpoint) else {
            throw ModelExecutionError.invalidConfiguration
        }
        let key = try CloudCredential.checked(apiKey, for: method)
        let headers = method == .anthropicKey
            ? ["x-api-key": key, "anthropic-version": "2023-06-01"]
            : ["Authorization": "Bearer " + key]
        if method == .miniMaxMPlan {
            let status: MiniMaxPlanStatus = try await catalogGET(
                URL(string: "https://www.minimax.io/v1/token_plan/remains")!, headers: headers
            )
            try status.status.check()
        }
        let endpoint = base.appendingPathComponent("models")
        let entries = try await catalogEntries(endpoint, headers: headers, paginates: method == .anthropicKey)
        var seen = Set<String>()
        let models = entries.compactMap { entry -> CloudModel? in
            let id = method == .geminiKey && entry.id.hasPrefix("models/")
                ? String(entry.id.dropFirst("models/".count)) : entry.id
            guard entry.lifecycle != "retired", id.utf8.count <= 200,
                  id.utf8.allSatisfy({ (33...126).contains($0) }),
                  method.supportsTextModel(id), seen.insert(id).inserted else { return nil }
            let label = (entry.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = label.isEmpty || label.contains(where: \.isNewline) ? id : String(label.prefix(200))
            return CloudModel(id: id, name: name)
        }
        guard !models.isEmpty else { throw ModelExecutionError.unexpectedResponse }
        return models
    }

    private func catalogEntries(
        _ endpoint: URL, headers: [String: String], paginates: Bool
    ) async throws -> [ProviderCatalog.Entry] {
        if !paginates {
            let response: ProviderCatalog = try await catalogGET(endpoint, headers: headers)
            return response.data
        }
        var entries: [ProviderCatalog.Entry] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<10 {
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "limit", value: "100")]
            if let cursor { components?.queryItems?.append(URLQueryItem(name: "after_id", value: cursor)) }
            guard let page = components?.url else { throw ModelExecutionError.invalidConfiguration }
            let response: ProviderCatalog = try await catalogGET(page, headers: headers)
            entries.append(contentsOf: response.data)
            guard response.hasMore == true else { return entries }
            guard let last = response.lastID, seen.insert(last).inserted else {
                throw ModelExecutionError.unexpectedResponse
            }
            cursor = last
        }
        throw ModelExecutionError.outputLimit
    }

    private func catalogGET<Value: Decodable>(_ url: URL, headers: [String: String]) async throws -> Value {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
        let response = try await exchange(request)
        try Task.checkCancellation()
        return try ModelTransport.decode(Value.self, from: response)
    }
}

private struct ProviderCatalog: Decodable {
    struct Entry: Decodable {
        let id: String
        let displayName: String?
        let lifecycle: String?

        enum CodingKeys: String, CodingKey {
            case id, lifecycle
            case displayName = "display_name"
        }
    }

    let data: [Entry]
    let hasMore: Bool?
    let lastID: String?
    enum CodingKeys: String, CodingKey {
        case data
        case hasMore = "has_more"
        case lastID = "last_id"
    }
}

struct MiniMaxStatus: Decodable {
    let code: Int
    enum CodingKeys: String, CodingKey { case code = "status_code" }

    func check() throws {
        switch code {
        case 0: break
        case 1004: throw ModelExecutionError.unauthorized
        case 1002, 1008, 1041, 1045: throw ModelExecutionError.rateLimited
        case 1000, 1001, 1024, 1033: throw ModelExecutionError.unavailable
        case 1039: throw ModelExecutionError.inputLimit
        default: throw ModelExecutionError.rejected
        }
    }
}

private struct MiniMaxPlanStatus: Decodable {
    let status: MiniMaxStatus
    enum CodingKeys: String, CodingKey { case status = "base_resp" }
}
