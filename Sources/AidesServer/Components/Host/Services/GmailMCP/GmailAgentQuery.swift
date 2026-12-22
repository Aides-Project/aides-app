import AidesCore
import Foundation

/// Google returns the latest message of a matching thread. Recheck every
/// predicate locally before disclosing even its subject or issuing a reference.
struct GmailAgentQuery {
    let query: String
    private let subject: String
    private let sender: String
    private let folder: String
    private let after: Date?
    private let before: Date?
    private let unread: Bool

    init(_ input: CJ) throws {
        func literal(_ key: String) throws -> String {
            guard let value = input[key] else { return "" }
            let text = try GmailMCPScreen.text(input.field(key),limit:512)
            guard value.stringValue != nil, text == text.trimmingCharacters(in:.whitespaces),
                  text.precomposedStringWithCompatibilityMapping.range(of:#"["\\{}():]"#,options:.regularExpression) == nil
            else { throw ComponentAdapterError.invalid }
            return text
        }
        func day(_ key: String) throws -> Date? {
            let value = try literal(key)
            if value.isEmpty { return nil }
            let utc = value + "T00:00:00Z"
            let parser = ISO8601DateFormatter()
            guard let day = parser.date(from:utc), parser.string(from:day) == utc, day.timeIntervalSince1970 >= 0 else {
                throw ComponentAdapterError.invalid
            }
            return day
        }
        guard try literal("cursor").isEmpty,
              input["unread"] == nil || input["unread"]?.boolValue != nil else { throw ComponentAdapterError.invalid }
        unread = input["unread"] == .bool(true)
        subject = try literal("keyword")
        sender = try literal("sender")
        folder = try literal("folder").uppercased()
        after = try day("after")
        before = try day("before")
        guard ["","INBOX","TRASH","STARRED","SENT"].contains(folder),
              after ?? .distantPast < before ?? .distantFuture,
              unread || !subject.isEmpty || !sender.isEmpty || !folder.isEmpty || after != nil || before != nil
        else { throw ComponentAdapterError.denied }
        var parts = ["in:" + (folder.isEmpty ? "inbox" : folder.lowercased())]
        if !subject.isEmpty { parts.append("subject:\"\(subject)\"") }
        if !sender.isEmpty { parts.append("from:\"\(sender)\"") }
        if let after { parts.append("after:\(Int(after.timeIntervalSince1970))") }
        if let before { parts.append("before:\(Int(before.timeIntervalSince1970))") }
        if unread { parts.append("is:unread") }
        query = parts.joined(separator:" ")
    }

    func matches(_ row: CJ) throws -> Bool {
        let labels = Set(row["labelIds"]?.strings ?? [])
        let timestamp = try row.field("date")
        let parser = ISO8601DateFormatter()
        if timestamp.contains(".") { parser.formatOptions = [.withInternetDateTime,.withFractionalSeconds] }
        guard timestamp.hasSuffix("Z"), let date = parser.date(from:timestamp),
              date >= after ?? .distantPast, date < before ?? .distantFuture,
              labels.contains(folder.isEmpty ? "INBOX" : folder),
              !labels.contains("DRAFT"), !labels.contains("TRASH") || folder == "TRASH",
              !unread || labels.contains("UNREAD"),
              sender.isEmpty || row["sender"]?.stringValue?.localizedCaseInsensitiveContains(sender) == true,
              subject.isEmpty || row["subject"]?.stringValue?.localizedCaseInsensitiveContains(subject) == true
        else { return false }
        return true
    }
}
