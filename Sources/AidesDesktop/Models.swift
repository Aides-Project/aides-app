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

extension Workspace {
    /// Name the route seen by the editor. A workspace peer is a separate
    /// recipient even when the model selected there is an offline one.
    func modelDestination(_ model: ModelProfile) -> String {
        if runsOnThisMac(model.kind) { return ccText("Runs on this Mac", "在这台 Mac 上运行") }
        let host = files.board.host.map { deviceLabel($0, includeHost: false) }
        if model.kind.isLocal {
            guard let host else { return ccText("Runs on the paired host", "在配对主机上运行") }
            return ccText("Runs on paired host “\(host)”", "在配对主机“\(host)”上运行")
        }
        let recipient = state.billingLabel(for: model)
        if isLocalMode { return ccText("To \(recipient) in the cloud", "发往云端 \(recipient)") }
        guard let host else {
            return ccText("To \(recipient) in the cloud via the paired host", "发往云端 \(recipient)，经由配对主机")
        }
        return ccText("To \(recipient) in the cloud via paired host “\(host)”", "发往云端 \(recipient)，经由配对主机“\(host)”")
    }
}
