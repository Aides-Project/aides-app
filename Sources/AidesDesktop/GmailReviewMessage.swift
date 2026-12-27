import AidesCore
import Foundation

/// Read only the fixed, leading fields of the host-generated Gmail projection.
/// The submitted body and original may contain any of those same headers. Never
/// search them for recipients, a quote boundary or an authorization decision.
struct GmailReviewMessage {
    enum Operation: String {
        case draft, send, reply, forward
    }

    struct Original {
        let from, replyTo, to, cc, date, subject, body: String
    }

    let operation: Operation
    let from, replyTo, to, cc, bcc, attachments, subject, body: String
    let original: Original?
    let includesLegacyOriginal: Bool

    init?(_ prompt: ServiceApprovalPrompt) {
        guard let review = prompt.gmailReview else { return nil }
        var input = Reader(prompt.message)
        guard let name = input.field("Gmail · "), let operation = Operation(rawValue: name),
              (operation == .draft) == (review == .draft),
              let from = input.field("From / 发件人: "), !from.isEmpty,
              let replyTo = input.field("Reply-To / 回复地址: "),
              let to = input.field("To / 收件人: "), !to.isEmpty,
              let cc = input.field("Cc / 抄送: "), let bcc = input.field("Bcc / 密送: "),
              let attachments = input.field("Attachments / 附件: "),
              let subject = input.field("Subject / 主题: ") else { return nil }
        if operation == .forward {
            guard input.consume("Includes the complete original below / 将转发下方原信全文\n") ||
                    prompt.gmailBodyBytes == nil else { return nil }
        }
        guard input.consume("Body / 正文 ↓\n") else { return nil }
        self.operation = operation
        self.from = from
        self.replyTo = replyTo
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.attachments = attachments
        self.subject = subject
        let quoted = operation == .reply || operation == .forward
        includesLegacyOriginal = quoted && prompt.gmailBodyBytes == nil
        guard let length = prompt.gmailBodyBytes else {
            // The older projection does not have a reliable boundary. Keep
            // all remaining bytes together instead of guessing from a label.
            body = input.rest
            original = nil
            return
        }
        guard (1...4096).contains(length), let body = input.take(length) else { return nil }
        self.body = body
        if quoted {
            guard input.consume("\n\nOriginal / 原信\n"), let from = input.field("From: "),
                  let replyTo = input.field("Reply-To: "), let to = input.field("To: "),
                  let cc = input.field("Cc: "), let date = input.field("Date: "),
                  let subject = input.field("Subject: "), input.consume("Original text ↓\n"),
                  !input.rest.isEmpty else { return nil }
            original = Original(from: from, replyTo: replyTo, to: to, cc: cc, date: date,
                                subject: subject, body: input.rest)
        } else {
            guard input.rest.isEmpty else { return nil }
            original = nil
        }
    }

    private struct Reader {
        private var remaining: ArraySlice<UInt8>
        init(_ value: String) { remaining = Array(value.utf8)[...] }
        var rest: String { String(decoding: remaining, as: UTF8.self) }

        mutating func consume(_ literal: String) -> Bool {
            guard remaining.starts(with: literal.utf8) else { return false }
            remaining = remaining.dropFirst(literal.utf8.count)
            return true
        }

        mutating func take(_ count: Int) -> String? {
            guard count <= remaining.count,
                  let text = String(bytes: remaining.prefix(count), encoding: .utf8) else { return nil }
            remaining = remaining.dropFirst(count)
            return text
        }

        mutating func field(_ prefix: String) -> String? {
            guard consume(prefix), let end = remaining.firstIndex(of: 10),
                  let value = take(end - remaining.startIndex), !value.contains(where: \.isNewline),
                  consume("\n") else { return nil }
            return value
        }
    }
}
