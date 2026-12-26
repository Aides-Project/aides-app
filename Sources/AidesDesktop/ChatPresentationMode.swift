import AidesCore
import Foundation

/// Emergency opt-out is process-wide. Restarting in text-only mode must not
/// destroy any saved presentations or change the user's normal permissions.
enum ChatPresentationMode {
    static let enabled = ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] != "1"

    static func durableText(_ message: Message) -> String {
        var copy = message
        copy.discardPrivateReply()
        return copy.text
    }

    static func allows(_ route: [String]) -> Bool {
        guard !enabled, route.first == "chat", route.count >= 2 else { return true }
        switch route[1] {
        case "artifacts": return false
        case "canvas": return route == ["chat", "canvas", "stop"]
        default: return route.count < 3 || route[2] != "cards"
        }
    }
}
