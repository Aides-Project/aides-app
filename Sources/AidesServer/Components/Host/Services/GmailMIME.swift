import AidesCore
import Foundation

/// Canonical subset written by this client. Never reconstruct a sendable
/// draft from untrusted headers or an arbitrary MIME tree. The caller pins
/// all bytes, including private recipients, before invoking the decoder.
struct GmailMIME {
    let nonce: UUID
    let fields: [String:CJ]
    let files: [(String,Data)]
    let data: Data
    let reply: String?

    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
            .replacingOccurrences(of:"=",with:"")
    }

    private static let headers = ["from":"From","to":"To","cc":"Cc","bcc":"Bcc","replyTo":"Reply-To"]

    static func generate(_ letter: MailCompose, files: [(String,Data)], reply: String?) throws -> Data {
        let nonce = UUID().uuidString
        let boundary = "=_aides_" + nonce
        let date = DateFormatter()
        date.locale = Locale(identifier:"en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT:0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        var headers = ["Date: " + date.string(from:Date()),"Message-ID: <" + nonce + "@aides.invalid>"]
        for key in MailCompose.headers {
            if let name = Self.headers[key], let list = letter.recipients[key], !list.isEmpty {
                headers.append(name + ": " + list.joined(separator:",\r\n "))
            }
        }
        if let reply { headers += ["In-Reply-To: " + reply,"References: " + reply] }
        headers += ["Subject: " + encodedWords(letter.fields["subject"] ?? ""), "MIME-Version: 1.0",
                    "Content-Type: multipart/mixed; boundary=\"" + boundary + "\"",""]
        func part(_ data: Data) -> String {
            data.base64EncodedString(options:[.lineLength76Characters,.endLineWithCarriageReturn,.endLineWithLineFeed])
        }
        let text = (letter.fields["body"] ?? "").replacingOccurrences(of:"\n",with:"\r\n")
        headers += ["--" + boundary,"Content-Type: text/plain; charset=utf-8",
                    "Content-Transfer-Encoding: base64","",part(Data(text.utf8))]
        for (raw,data) in files {
            let name = try ContentPartBudget.attachmentName(raw).utf8.map { String(format:"%%%02X",$0) }.joined()
            headers += ["--" + boundary,"Content-Type: application/octet-stream",
                        "Content-Disposition: attachment; filename*=utf-8''" + name,
                        "Content-Transfer-Encoding: base64","",part(data)]
        }
        headers += ["--" + boundary + "--",""]
        return Data(headers.joined(separator:"\r\n").utf8)
    }

    init(_ data: Data) throws {
        let invalid = ComponentAdapterError.conflict
        guard let raw = String(data:data,encoding:.ascii),
              let split = raw.range(of:"\r\n\r\n"), raw[..<split.lowerBound].utf8.count < 65536
        else { throw invalid }
        let lines = raw[..<split.lowerBound].replacingOccurrences(of:"\r\n ",with:" ").components(separatedBy:"\r\n")
        var headers = [String:String]()
        for line in lines {
            guard let separator = line.range(of:": ") else { throw invalid }
            let name = String(line[..<separator.lowerBound])
            guard headers[name] == nil else { throw invalid }
            headers[name] = String(line[separator.upperBound...])
        }
        guard let id = headers["Message-ID"], let nonce = UUID(uuidString:String(id.dropFirst().prefix(36))),
              id == "<" + nonce.uuidString + "@aides.invalid>", let subject = headers["Subject"] else { throw invalid }
        self.data = data
        self.nonce = nonce
        self.reply = headers["In-Reply-To"]
        var fields = Self.headers.mapValues { CJ.string(headers[$0] ?? "") }
        fields["subject"] = .string(try subject.split(separator:" ").map { item in
            guard item.hasPrefix("=?UTF-8?B?"), item.hasSuffix("?="),
                  let bytes = Data(base64Encoded:String(item.dropFirst(10).dropLast(2))),
                  let text = String(data:bytes,encoding:.utf8) else { throw invalid }
            return text
        }.joined())
        let boundary = "--=_aides_" + nonce.uuidString
        let sections = String(raw[split.upperBound...]).components(separatedBy:boundary)
        guard (3...8).contains(sections.count), sections.first == "", sections.last == "--\r\n" else { throw invalid }
        var files = [(String,Data)](), total = 0
        for (index,part) in sections.dropFirst().dropLast().enumerated() {
            guard let split = part.range(of:"\r\n\r\n"),
                  let bytes = Data(base64Encoded:part[split.upperBound...].replacingOccurrences(of:"\r\n",with:""))
            else { throw invalid }
            if index == 0 {
                guard let body = String(data:bytes,encoding:.utf8) else { throw invalid }
                fields["body"] = .string(body.replacingOccurrences(of:"\r\n",with:"\n"))
            } else {
                total += bytes.count
                guard total <= GmailMail.maxFiles, let start = part.range(of:"filename*=utf-8''"),
                      let encoded = part[start.upperBound...].components(separatedBy:"\r\n").first,
                      let name = encoded.removingPercentEncoding else { throw invalid }
                files.append((try ContentPartBudget.attachmentName(name),bytes))
            }
        }
        self.fields = fields
        self.files = files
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
