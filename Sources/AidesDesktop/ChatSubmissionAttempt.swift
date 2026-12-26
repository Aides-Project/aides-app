import AidesCore
import CryptoKit
import Foundation

/// A failed transport is not proof of a failed send. Keep only a fingerprint
/// and cursor in memory, never the draft, an attachment or cloud permission.
struct ChatSubmissionAttempt {
    let requestID = UUID()
    let workspace: UUID?
    let device: UUID
    let chat: UUID
    private let digest: Data
    private let lastInput: UUID?

    init(workspace: UUID?, device: UUID, chat: Chat, body: some Encodable) throws {
        self.workspace = workspace
        self.device = device
        self.chat = chat.id
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        digest = Data(SHA256.hash(data: try encoder.encode(body)))
        lastInput = chat.messages.last(where: { $0.role == .user })?.id
    }

    func matches(_ other: Self) -> Bool {
        workspace == other.workspace && device == other.device && chat == other.chat && digest == other.digest
    }

    enum Readback { case accepted, missing, uncertain }

    /// Older hosts assign their own ID. A matching new line on those hosts
    /// can also be another client's message, so leave the decision to the user.
    func readback(in state: AppState, text: String, labels: [ChatAttachmentLabel]) -> Readback {
        guard let current = state.chats.first(where: { $0.id == chat }) else { return .uncertain }
        let expected = ChatSubmission.messageID(device: device, chat: chat, request: requestID)
        if current.messages.contains(where: { $0.role == .user && $0.id == expected }) { return .accepted }
        let start: Int
        if let lastInput {
            guard let anchor = current.messages.firstIndex(where: { $0.id == lastInput }) else { return .uncertain }
            start = anchor + 1
        } else {
            start = 0
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return current.messages.dropFirst(start).contains {
            $0.role == .user && $0.text == trimmed && ($0.attachments ?? []) == labels
        } ? .uncertain : .missing
    }
}
