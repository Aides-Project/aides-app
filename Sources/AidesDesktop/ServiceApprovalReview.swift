import AidesCore
import Foundation
import Observation

/// One exact operation and prompt at a time. Never publish service
/// questions to AppState, drafts, or a different workspace session.
@MainActor @Observable
final class ServiceApprovalReview {
    enum Notice { case expired, unavailable, unconfirmed, invalid }

    let operationID: UUID
    private(set) var prompt: ServiceApprovalPrompt?
    private(set) var notice: Notice?

    private let current: () -> Bool
    private let request: (ServiceApprovalAnswer?) async throws -> ServiceApprovalState
    private var consumed = Set<UUID>()
    private var revision = 0
    private var sending = false

    init(operationID: UUID, current: @escaping () -> Bool,
         request: @escaping (ServiceApprovalAnswer?) async throws -> ServiceApprovalState) {
        self.operationID = operationID
        self.current = current
        self.request = request
    }

    convenience init(task: UUID, operationID: UUID, client: ServerClient, current: @escaping () -> Bool) {
        let route = ["tasks", task.uuidString, "service-approval"]
        self.init(operationID: operationID, current: current) { answer in
            if let answer { return try await client.post(route, body: answer) }
            return try await client.get(route)
        }
    }

    func canOpen(_ id: UUID) -> Bool {
        !sending && !consumed.contains(id) && current()
    }

    func discard() {
        revision += 1
        prompt = nil
    }

    func expire(_ id: UUID, now: Date = .now) {
        guard let prompt, prompt.id == id, prompt.expiresAt <= now else { return }
        consumed.insert(id)
        discard()
        notice = .expired
    }

    func watch() async {
        while !Task.isCancelled, current(), await refresh() {
            do { try await Task.sleep(for: .seconds(1.5)) }
            catch { return }
        }
    }

    /// One reader per visible task. An answer invalidates any concurrent GET,
    /// including one that succeeded before cancellation reached URLSession.
    func refresh() async -> Bool {
        guard current(), !Task.isCancelled else { discard(); return false }
        guard !sending else { return true }
        let start = revision
        do {
            let next = try await request(nil).prompt
            guard !Task.isCancelled, current(), start == revision else { return true }
            if notice == .unavailable { notice = nil }
            guard let next, !consumed.contains(next.id) else {
                prompt = nil
                return true
            }
            guard next.operationID == operationID, next.isDisplayable,
                  prompt?.id != next.id || prompt == next else {
                discard()
                notice = .invalid
                return false
            }
            if prompt != next {
                prompt = next
                notice = nil
            }
            expire(next.id)
            return true
        } catch {
            guard !Task.isCancelled, current(), start == revision else { return true }
            discard()
            if case ServerError.response(404, _) = error { return false }
            if notice == nil { notice = .unavailable }
            return true
        }
    }

    /// Only called by a human action. Do not retry an uncertain POST, even
    /// if the next read still advertises the same question.
    func respond(to id: UUID, choice: String?) async {
        expire(id)
        guard let prompt, prompt.id == id, current(), !Task.isCancelled,
              choice == nil || prompt.choices.contains(where: { $0.id == choice }),
              consumed.insert(id).inserted else { return }
        discard()
        sending = true
        defer { sending = false }
        do {
            let reply = try await request(.init(id: id, operationID: operationID, choice: choice))
            guard reply.prompt == nil else { throw ServerError.invalidResponse }
        } catch {
            guard current(), !Task.isCancelled else { return }
            if case ServerError.response(409, _) = error { notice = .expired }
            else { notice = .unconfirmed }
        }
    }
}

/// The authenticated host reserves this provider and these tool names for its
/// own final review. A Google tool may ask a separate question in the same
/// operation. Neither the subject nor the message text can choose the review.
enum GmailWriteReview: String {
    case draft = "Aides · Draft"
    case send = "Aides · Send"

    static let provider = "Aides · Gmail"
}

extension ServiceApprovalPrompt {
    var gmailReview: GmailWriteReview? {
        provider == GmailWriteReview.provider ? GmailWriteReview(rawValue: tool) : nil
    }

    fileprivate var validReview: Bool {
        if provider != GmailWriteReview.provider { return gmailBodyBytes == nil && !tool.hasPrefix("Aides · ") }
        return gmailReview != nil && GmailReviewMessage(self) != nil && choices.count == 2 &&
            choices.contains { $0.id == "DENY_ONCE" && $0.denies && !$0.persistent } &&
            choices.contains { $0.id == "ALLOW_ONCE" && !$0.denies && !$0.persistent }
    }
}

private extension ServiceApprovalPrompt {
    var isDisplayable: Bool {
        func literal(_ value: String, multiline: Bool = false) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !value.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) && !(multiline && [9, 10, 13].contains($0.value))
                }
        }
        return validReview && literal(provider) && literal(account) && literal(tool) && literal(question) &&
            literal(message, multiline: true) && !choices.isEmpty &&
            Set(choices.map(\.id)).count == choices.count && Set(choices.map(\.label)).count == choices.count &&
            choices.allSatisfy { literal($0.id) && literal($0.label) && !($0.persistent && $0.denies) }
    }
}
