import AidesCore
import Foundation

enum ChatGPTLinks {
    static let usage = URL(string: "https://chatgpt.com/settings/usage")!
}

extension Chat {
    var icon: String {
        switch role {
        case .area: "square.grid.2x2"
        case .project: "folder"
        case .task, .secretary: "bubble.left"
        }
    }
}

extension Message {
    var isUser: Bool { role == .user }
}

extension ModelProfile {
    var kindLabel: String { kind.label }
}

extension ProviderKind {
    var label: String {
        switch self {
        case .mlx: "MLX"
        case .ollama: L10n.text("Ollama (legacy)")
        case .openAI: "OpenAI API"
        case .chatGPT: CloudConnectionMethod.chatGPTSubscription.displayLabel
        case .claude: "Claude API"
        case .xAI: "xAI API"
        case .gemini: "Gemini API"
        case .deepSeek: "DeepSeek API"
        case .qwen: "Qwen"
        case .miniMax: "MiniMax"
        case .codex: "Codex CLI"
        case .claudeCode: "Claude Code CLI"
        case .mock: L10n.text("Mock (development)")
        }
    }

}

extension CloudConnectionMethod {
    func chatBillingLabel(in language: AppLanguage) -> String {
        let name = provider.displayLabel
        let method = displayLabel(in: language)
        return method.hasPrefix(name + " ") ? method : "\(name) (\(method))"
    }
}

extension AppState {
    func billingLabel(for model: ModelProfile) -> String {
        guard let connection = cloudConnection(for: model) else { return model.kindLabel }
        return connection.method.chatBillingLabel(in: DesktopLocalization.shared.language)
    }
}
