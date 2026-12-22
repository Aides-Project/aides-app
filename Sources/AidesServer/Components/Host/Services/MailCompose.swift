import AidesCore
import Foundation

/// Provider-independent, plain-text composition. A list is deliberately not
/// RFC 5322 free-form syntax: no groups, comments, display names or routes.
struct MailCompose: Sendable {
    static let headers = ["from","to","cc","bcc","replyTo"]
    static let keys = Set(headers + ["subject","body","source","sourceTitle","attachments"])
    let fields: [String:String]
    let recipients: [String:[String]]
    let attachments: [String]

    static func address(_ value: String) throws -> String {
        let parts = value.components(separatedBy: "@")
        guard parts.count == 2, value.utf8.count <= 254, (1...64).contains(parts[0].utf8.count),
              !parts[0].hasPrefix("."), !parts[0].hasSuffix("."), !parts[0].contains(".."),
              parts[0].wholeMatch(of: /[A-Za-z0-9.!#$%&'*+\-=?^_`{|}~]+/) != nil,
              parts[1].contains("."), parts[1].components(separatedBy: ".").allSatisfy({
                  (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                      && $0.wholeMatch(of: /[A-Za-z0-9-]+/) != nil
              }) else { throw ComponentAdapterError.invalid }
        return value
    }

    init(_ input: CJ, sending: Bool = false, local: Bool = false) throws {
        var fields = [String:String](), lists = [String:[String]]()
        for key in Self.keys {
            guard let value = input[key]?.stringValue,
                  value.utf8.count <= (key == "subject" ? 998 : key == "body" ? 16384 : 8192),
                  !value.contains("\r"), ComponentContentText.safe(value, multiline: key == "body")
            else { throw ComponentAdapterError.invalid }
            if Self.headers.contains(key) {
                let items = try value.isEmpty ? [] : value.components(separatedBy: ",").map {
                    try Self.address($0.trimmingCharacters(in: CharacterSet(charactersIn: " ")))
                }
                guard items.count <= 100 else { throw ComponentAdapterError.limit }
                fields[key] = items.joined(separator: ", ")
                lists[key] = items
            } else { fields[key] = value }
        }
        let addresses = ["to","cc","bcc"].flatMap { lists[$0] ?? [] }.map { $0.lowercased() }
        let tokens = fields["attachments"] ?? ""
        let files = tokens.isEmpty ? [] : tokens.components(separatedBy: ",")
        guard lists["from"]?.count == 1 || local && lists["from"]?.isEmpty == true, !sending || !addresses.isEmpty,
              addresses.count <= 100, Set(addresses).count == addresses.count,
              fields["source"]?.isEmpty == fields["sourceTitle"]?.isEmpty,
              files.count <= 5, Set(files).count == files.count, !files.contains("")
        else { throw ComponentAdapterError.invalid }
        self.fields = fields
        self.recipients = lists
        self.attachments = files
    }

    var json: [String:CJ] { fields.mapValues(CJ.string) }

    /// The approved payload is pinned independently by the gateway. Render
    /// all recipients and the entire literal body, never an abbreviated list.
    func review(identity: String?, files: [MailAttachment]) throws -> String {
        guard files.count == attachments.count else { throw ComponentAdapterError.denied }
        let summary = [identity.map { "SEND · " + $0 } ?? "SAVE REMOTE DRAFT",
                       "Original: " + (fields["sourceTitle"] ?? ""),
                       "From: " + (fields["from"] ?? ""), "Reply-To: " + (fields["replyTo"] ?? ""),
                       "To: " + (fields["to"] ?? ""), "Cc: " + (fields["cc"] ?? ""),
                       "Bcc: " + (fields["bcc"] ?? ""), "Subject: " + (fields["subject"] ?? "")]
        return (summary + files.map { "Attachment: \($0.name) (\($0.size) bytes) · SHA-256 \($0.digest)" }
            + ["Body ↓", fields["body"] ?? ""]).joined(separator: "\n")
    }

    static func template(mode: String, from: String, sender: [String], reply: [String], to: [String],
                         cc: [String], subject: String, text: String, source: String, title: String) throws -> Self {
        guard ["reply","replyAll","forward"].contains(mode), !sender.isEmpty else { throw ComponentAdapterError.invalid }
        var used = Set([from.lowercased()])
        func distinct(_ list: [String]) -> String {
            list.filter { used.insert($0.lowercased()).inserted }.joined(separator: ", ")
        }
        let forward = mode == "forward"
        let target = forward ? "" : distinct(reply.isEmpty ? sender : reply)
        let copies = mode == "replyAll" ? distinct(to + cc) : ""
        let prefix = forward ? "Fwd: " : "Re: "
        let quote = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        return try Self(.object([
            "from":.string(from), "to":.string(target), "cc":.string(copies), "bcc":.string(""),
            "replyTo":.string(""), "source":.string(source), "sourceTitle":.string(title),
            "subject":.string(subject.lowercased().hasPrefix(prefix.lowercased()) ? subject : prefix + subject),
            "body":.string("\n\n" + title + "\n" + quote), "attachments":.string("")
        ]))
    }
}

struct MailAttachment: Codable, Equatable, Sendable {
    let blob: String
    let name: String
    let size: Int
    let digest: String
}
