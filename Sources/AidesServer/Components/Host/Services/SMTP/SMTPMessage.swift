import Foundation

/// H1/M7 verify the token and grant. Recheck order, name, length and content
/// immediately before building the only representation eligible for SMTP.
struct SMTPAttachment: Sendable {
    let token: String
    let pin: MailAttachment
    let data: Data
}

/// A closed 7-bit MIME format. Never forward raw headers, source messages,
/// local paths, attachment tokens or service IDs to the submission server.
struct SMTPMessage: Sendable {
    let sender: String
    let envelope: [String]
    let messageID: String
    let data: Data

    init(mail: MailCompose, sender: String, files: [SMTPAttachment], parent:String? = nil) throws {
        try self.init(mail:mail,sender:sender,files:files,draft:nil,parent:parent)
    }

    // Separate constructor returns bytes only, never a submittable message.
    static func draft(_ mail:MailCompose, files:[SMTPAttachment], id:UUID) throws -> Data {
        try Self(mail:mail,sender:mail.fields["from"] ?? "",files:files,draft:id).data
    }

    private init(mail: MailCompose, sender: String, files: [SMTPAttachment], draft:UUID?, parent:String? = nil) throws {
        guard mail.fields["from"] == sender, files.map(\.token) == mail.attachments else {
            throw ComponentAdapterError.conflict
        }
        self.sender = try MailCompose.address(sender)
        envelope = ["to", "cc", "bcc"].flatMap { mail.recipients[$0] ?? [] }
        guard draft != nil || !envelope.isEmpty, let subject = mail.fields["subject"], let body = mail.fields["body"],
              !subject.contains(where: \.isNewline) else { throw ComponentAdapterError.invalid }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(secondsFromGMT: 0)
        stamp.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        messageID = (draft ?? UUID()).uuidString.lowercased() + "@aides.invalid"
        var headers = ["Date: " + stamp.string(from: Date()), "Message-ID: <\(messageID)>", "From: " + sender]
        if let parent {
            guard draft == nil, IMAPMessage.messageID(Data(("Message-ID: " + parent).utf8)) == parent else {
                throw ComponentAdapterError.invalid
            }
            headers += ["In-Reply-To: " + parent, "References: " + parent]
        }
        for (key, name) in [("replyTo", "Reply-To"), ("to", "To"), ("cc", "Cc")] {
            if let list = mail.recipients[key], !list.isEmpty {
                headers.append(name + ": " + list.joined(separator: ",\r\n "))
            }
        }
        if draft != nil, let bcc = mail.recipients["bcc"], !bcc.isEmpty {
            headers.append("Bcc: " + bcc.joined(separator:",\r\n "))
        }
        headers += ["Subject: " + Self.encodedWords(subject), "MIME-Version: 1.0"]
        let boundary = "=_aides_" + UUID().uuidString
        if !files.isEmpty {
            headers += ["Content-Type: multipart/mixed; boundary=\"\(boundary)\"", "", "--" + boundary]
        }
        headers += ["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64", ""]
        var message = Data((headers.joined(separator: "\r\n") + "\r\n").utf8)
        func part(_ bytes: Data) {
            message.append(bytes.base64EncodedData(options: [.lineLength76Characters, .endLineWithCarriageReturn,
                                                             .endLineWithLineFeed]))
            message.append(contentsOf: [13, 10])
        }
        part(Data(body.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        for file in files {
            let pin = file.pin
            guard pin.size == file.data.count, pin.size <= 8 << 20,
                  pin.name.utf8.count <= 255, try ContentPartBudget.attachmentName(pin.name).utf8.elementsEqual(pin.name.utf8),
                  ComponentAdapterHost.digest(file.data) == pin.digest else { throw ComponentAdapterError.conflict }
            let name = pin.name.utf8.map { String(format: "%%%02X", $0) }.joined()
            let fields = ["--" + boundary, "Content-Type: application/octet-stream",
                          "Content-Disposition: attachment;\r\n filename*=utf-8''" + name,
                          "Content-Transfer-Encoding: base64", ""]
            message.append(contentsOf: (fields.joined(separator: "\r\n") + "\r\n").utf8)
            part(file.data)
        }
        if !files.isEmpty { message.append(contentsOf: ("--" + boundary + "--\r\n").utf8) }
        // No line can start with a dot. Only the protocol driver adds the
        // terminator, after rechecking authorization for the final time.
        data = message
    }

    private static func encodedWords(_ subject: String) -> String {
        var words = [String]()
        var chunk = Data()
        func flush() {
            if !chunk.isEmpty { words.append("=?UTF-8?B?" + chunk.base64EncodedString() + "?=") }
            chunk.removeAll(keepingCapacity: true)
        }
        // Even the first line, including "Subject: ", stays within 76 bytes.
        for scalar in subject.unicodeScalars {
            if chunk.count + scalar.utf8.count > 39 { flush() }
            chunk.append(contentsOf: scalar.utf8)
        }
        flush()
        return words.joined(separator: "\r\n ")
    }
}
