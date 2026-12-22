import AidesCore
import Foundation

struct IMAPFolder: Sendable {
    let name: String
    let displayName: String
    let role: String?

    // IMAP4rev1 uses modified UTF-7. Never use a decoded label as an identifier.
    static func decode(_ name: String) throws -> String {
        let parts = name.split(separator: "&", omittingEmptySubsequences: false)
        var result = String(parts[0])
        for part in parts.dropFirst() {
            guard let end = part.firstIndex(of: "-") else { throw ComponentAdapterError.invalid }
            var encoded = part[..<end].replacingOccurrences(of: ",", with: "/")
            if encoded.isEmpty {
                result += "&"
            } else {
                while encoded.count % 4 != 0 { encoded += "=" }
                guard let data = Data(base64Encoded: encoded), data.count.isMultiple(of: 2),
                      let value = String(data: data, encoding: .utf16BigEndian)
                else { throw ComponentAdapterError.invalid }
                result += value
            }
            result += part[part.index(after: end)...]
        }
        return result
    }
}

struct IMAPFrame {
    let line: String
    let literal: Data?
    let tail: String

    func code(_ key: String) -> [String]? {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, parts[1].uppercased() == "OK", parts[2].first == "[",
              let close = parts[2].firstIndex(of: "]") else { return nil }
        let fields = parts[2][..<close].dropFirst().split(separator: " ")
        return fields.first?.uppercased() == key ? fields.dropFirst().map(String.init) : nil
    }
}

/// Strictly sequential. Only typed methods leave this file. Literal octets
/// are read separately so mail text cannot fabricate tagged completions.
final class IMAPWire {
    private let stream: ServiceMailStream
    private let session: ServiceSession
    private var sequence = 0
    private var capabilities = Set<String>()
    private var rev2: Bool { capabilities.contains("IMAP4REV2") && !capabilities.contains("IMAP4REV1") }

    init(_ stream: ServiceMailStream, session: ServiceSession) {
        self.stream = stream
        self.session = session
    }

    private func quote(_ string: String, utf8: Bool = false) throws -> String {
        guard !string.isEmpty, string.utf8.count <= 1024, utf8 || string.utf8.allSatisfy({ $0 < 128 }),
              string.rangeOfCharacter(from: .controlCharacters) == nil, !string.contains(where: \.isNewline)
        else { throw ComponentAdapterError.invalid }
        let escaped = string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }

    private func line(limit: Int = 8192) async throws -> String {
        let bytes = try await stream.readLine(limit: limit)
        guard let value = String(data: bytes, encoding: .utf8), !bytes.contains(0)
        else { throw ComponentAdapterError.invalid }
        return value
    }

    private func command(_ text: String, literalLimit: Int = 0, continuation: Data? = nil,
                         lineLimit: Int = 8192) async throws -> [IMAPFrame] {
        try await session.check()
        sequence += 1
        guard sequence <= 64, text.utf8.count <= 8000, !text.contains(where: \.isNewline)
        else { throw ComponentAdapterError.limit }
        let tag = "A\(sequence)"
        try await stream.write(Data("\(tag) \(text)\r\n".utf8))
        var rows = [IMAPFrame]()
        var pending = continuation
        var bytes = 0
        while rows.count <= 1024 {
            let head = try await line(limit: lineLimit)
            bytes += head.utf8.count
            guard bytes <= 2 << 20 else { throw ComponentAdapterError.limit }
            if head == "+" || head.hasPrefix("+ ") {
                guard let data = pending else { throw ComponentAdapterError.invalid }
                pending = nil
                try await session.check()
                try await stream.write(data + Data("\r\n".utf8))
                continue
            }
            let words = head.split(separator: " ", maxSplits: 2)
            guard words.count >= 2 else { throw ComponentAdapterError.invalid }
            if words[0] == tag {
                try await session.check()
                if ["NO", "BAD"].contains(words[1].uppercased()) { throw IMAPError.rejected }
                guard words[1].uppercased() == "OK", pending == nil else { throw ComponentAdapterError.invalid }
                return rows + [IMAPFrame(line: head, literal: nil, tail: "")]
            }
            guard words[0] == "*" else { throw ComponentAdapterError.invalid }
            if words[1].uppercased() == "BYE" { throw ServiceTransportError.connection }
            if head.hasSuffix("}"), let start = head.lastIndex(of: "{"),
               (words[1].uppercased() == "LIST" || UInt32(words[1]) != nil) {
                guard literalLimit > 0, let count = Int(head[start...].dropFirst().dropLast()),
                      (0...literalLimit).contains(count) else { throw ComponentAdapterError.limit }
                let literal = try await stream.read(count: count)
                let tail = try await line()
                guard !tail.hasSuffix("}") else { throw ComponentAdapterError.invalid }
                rows.append(IMAPFrame(line: String(head[..<start]), literal: literal, tail: tail))
            } else {
                rows.append(IMAPFrame(line: head, literal: nil, tail: ""))
            }
        }
        throw ComponentAdapterError.limit
    }

    private func discover() async throws {
        let rows = try await command("CAPABILITY")
        let data = rows.filter { $0.line.uppercased().hasPrefix("* CAPABILITY ") }
        guard data.count == 1 else { throw ComponentAdapterError.invalid }
        capabilities = Set(data[0].line.uppercased().split(separator: " ").dropFirst(2).map(String.init))
        guard rev2 || capabilities.contains("IMAP4REV1") else { throw ComponentAdapterError.unavailable }
    }

    func authenticate(user: String, password: String) async throws {
        let greeting = try await line()
        guard greeting.uppercased().hasPrefix("* OK ") else { throw ComponentAdapterError.denied }
        try await discover()
        try HostAccount.validate(user, limit: 512)
        try HostAccount.validate(password, limit: 1024)
        if capabilities.contains("AUTH=PLAIN") {
            let payload = Data(("\0" + user + "\0" + password).utf8).base64EncodedData()
            _ = try await command("AUTHENTICATE PLAIN", continuation: payload)
        } else {
            guard !capabilities.contains("LOGINDISABLED") else { throw ComponentAdapterError.unavailable }
            _ = try await command("LOGIN \(quote(user)) \(quote(password))")
        }
        try await discover()
        guard !capabilities.contains("X-GM-EXT-1") else { throw ComponentAdapterError.denied }
    }

    func folders() async throws -> [IMAPFolder] {
        let rows = try await command("LIST \"\" \"*\"", literalLimit: 1024)
        var result = [IMAPFolder]()
        var names = Set<String>()
        for row in rows where row.line.uppercased().hasPrefix("* LIST ") {
            let text = row.line.dropFirst(7)
            guard let parts = text.wholeMatch(of: /\(([^()]*)\) (?:NIL|"[^"]*") (.*)/)
            else { throw ComponentAdapterError.invalid }
            let flags = Set(parts.1.lowercased().split(separator: " ").map(String.init))
            if !flags.isDisjoint(with: ["\\noselect","\\nonexistent"]) { continue }
            let name: String
            if let raw = row.literal {
                guard parts.2.isEmpty, row.tail.isEmpty, let decoded = String(data: raw, encoding: .utf8)
                else { throw ComponentAdapterError.invalid }
                name = decoded
            } else if parts.2.first == "\"" {
                guard parts.2.count >= 2, parts.2.last == "\"" else { throw ComponentAdapterError.invalid }
                name = parts.2.dropFirst().dropLast().replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            } else {
                guard !parts.2.contains(" ") else { throw ComponentAdapterError.invalid }
                name = String(parts.2)
            }
            _ = try quote(name, utf8: rev2)
            let label = try rev2 ? name : IMAPFolder.decode(name)
            try HostAccount.validate(label, limit: 1024)
            let roles = ["trash","sent","archive","drafts","junk"].filter { flags.contains("\\" + $0) }
            guard roles.count <= 1, names.insert(name).inserted, names.count <= 500
            else { throw ComponentAdapterError.invalid }
            let role = name.uppercased() == "INBOX" ? "inbox" : roles.first
            result.append(IMAPFolder(name: name, displayName: label, role: role))
        }
        return result
    }
}
