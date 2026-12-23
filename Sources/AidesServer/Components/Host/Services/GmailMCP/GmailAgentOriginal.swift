import AidesCore
import Foundation

/// PLAIN_TEXT loses Reply-To, hidden parts and the distinction between
/// rendered HTML and the original. Only accept a bounded, single plain-text
/// part that the user can inspect in full. No decoding of attachment data.
struct GmailAgentOriginal: Sendable {
    let sender: String
    let replyTo: String?
    let to: String
    let cc: String
    let subject: String
    let date: String
    let body: String
    let digest: String

    init(_ source: String) throws {
        let invalid = ComponentAdapterError.invalid
        guard source.utf8.count <= 65536 else { throw ComponentAdapterError.limit }
        let raw: String
        if source.contains("\r\n") {
            raw = source
        } else {
            var encoded = source.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
            encoded += String(repeating:"=", count:(4 - encoded.utf8.count % 4) % 4)
            guard let data = Data(base64Encoded:encoded), let text = String(data:data,encoding:.utf8) else { throw invalid }
            raw = text
        }
        digest = try TaskBasis.fingerprint(raw)
        guard let split = raw.range(of:"\r\n\r\n"), raw[..<split.lowerBound].utf8.count <= 24576 else { throw invalid }
        var headers = [String:String]()
        let unique: Set<String> = ["from","to","cc","reply-to","subject","date","content-type","content-transfer-encoding"]
        for line in raw[..<split.lowerBound].components(separatedBy:"\r\n") {
            guard let index = line.firstIndex(of:":"), line.utf8.count <= 998,
                  line[..<index].wholeMatch(of:/[A-Za-z0-9-]+/) != nil,
                  !line.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
            else { throw invalid }
            let key = line[..<index].lowercased()
            guard !["bcc","sender","return-receipt-to","disposition-notification-to"].contains(key),
                  !key.hasPrefix("resent-"), !key.hasPrefix("content-") || unique.contains(key) else { throw invalid }
            if unique.contains(key) {
                let value = line[line.index(after:index)...].trimmingCharacters(in:.whitespaces)
                guard headers[key] == nil, !value.isEmpty, !value.contains("=?") else { throw invalid }
                headers[key] = try GmailMCPScreen.text(value,limit:998)
            }
        }
        let contentType = headers["content-type"]?.lowercased() ?? "text/plain"
        guard contentType.wholeMatch(of:/text\/plain(?:; *charset=(?:"utf-8"|utf-8|us-ascii))?/) != nil,
              ["7bit","8bit"].contains(headers["content-transfer-encoding"]?.lowercased() ?? "7bit"),
              let title = headers["subject"], let sent = headers["date"] else { throw invalid }
        func addresses(_ field: String) throws -> String {
            guard let value = headers[field] else { return "" }
            return try value.components(separatedBy:",").map {
                try MailCompose.address($0.trimmingCharacters(in:.whitespaces))
            }.joined(separator:", ")
        }
        sender = try MailCompose.address(headers["from"] ?? "")
        replyTo = try headers["reply-to"].map(MailCompose.address)
        to = try addresses("to")
        cc = try addresses("cc")
        guard !to.isEmpty else { throw invalid }
        subject = title
        date = sent
        let text = raw[split.upperBound...].replacingOccurrences(of:"\r\n",with:"\n")
        guard !text.contains("\r"), !text.isEmpty else { throw invalid }
        body = try GmailMCPScreen.text(text,limit:8192,multiline:true)
    }

    func validate(_ mail: GmailMCPMail, forwarding: Bool) throws {
        let prefix = forwarding ? "Fwd: " : "Re: "
        guard !subject.lowercased().hasPrefix(prefix.lowercased()),
              mail.subject == prefix + subject, forwarding || mail.to == [replyTo ?? sender]
        else { throw ComponentAdapterError.conflict }
    }

    var preview: String {
        ["Original / 原信", "From: " + sender, "Reply-To: " + (replyTo ?? "—"),
         "To: " + to, "Cc: " + cc, "Date: " + date, "Subject: " + subject,
         "Original text ↓",body].joined(separator:"\n")
    }
}
