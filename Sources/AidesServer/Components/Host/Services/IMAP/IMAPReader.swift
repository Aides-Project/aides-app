import AidesCore
import Foundation

struct IMAPReference: Codable, Equatable, Sendable {
    let folder: String
    let validity: UInt32
    let uid: UInt32
}

struct IMAPMessage: Sendable {
    let ref: IMAPReference
    let headers: Data
    let date: Date
    let size: Int
    let seen: Bool
    let starred: Bool
    let draft: Bool
    let version: String
}

struct IMAPPage: Sendable {
    let validity: UInt32
    let messages: [IMAPMessage]
    let next: UInt32?
}

struct IMAPSearch: Sendable {
    let beforeUID: UInt32?
    let unread: Bool
    let sender: String?
    let keyword: String?
    let after: Date?
    let before: Date?
    let limit: Int

    static func formatter(_ format: String) -> DateFormatter {
        let result = DateFormatter()
        result.locale = Locale(identifier: "en_US_POSIX")
        result.timeZone = TimeZone(secondsFromGMT: 0)
        result.dateFormat = format
        return result
    }

    init(beforeUID: UInt32?, unread: Bool, sender: String?, keyword: String?,
         after: String?, before: String?, limit: Int) throws {
        guard (1...50).contains(limit), beforeUID != 0 else { throw ComponentAdapterError.invalid }
        func date(_ text: String?) throws -> Date? {
            guard let text, !text.isEmpty else { return nil }
            let format = Self.formatter("yyyy-MM-dd")
            guard text.utf8.count == 10, let value = format.date(from: text), format.string(from: value) == text
            else { throw ComponentAdapterError.invalid }
            return value
        }
        self.after = try date(after)
        self.before = try date(before)
        if let start = self.after, let end = self.before, start >= end { throw ComponentAdapterError.invalid }
        self.beforeUID = beforeUID
        self.unread = unread
        self.sender = sender?.isEmpty == false ? sender : nil
        self.keyword = keyword?.isEmpty == false ? keyword : nil
        self.limit = limit
    }
}

extension IMAPClient {
    func page(folder: String, validity: UInt32? = nil, beforeUID: UInt32? = nil, unread: Bool = false,
              sender: String? = nil, keyword: String? = nil, after: String? = nil, before: String? = nil,
              limit: Int = 50) async throws -> IMAPPage {
        try require("mail.list")
        guard beforeUID == nil || validity != nil else { throw ComponentAdapterError.invalid }
        let query = try IMAPSearch(beforeUID: beforeUID, unread: unread, sender: sender, keyword: keyword,
                                   after: after, before: before, limit: limit)
        return try await connected { wire in
            let generation = try await wire.select(folder, validity: validity)
            let ids = try await wire.search(query)
            let batch = ids.prefix(limit)
            let items = try await wire.fetch(batch.map { IMAPReference(folder: folder, validity: generation, uid: $0) },
                                             namespace: namespace)
            // INTERNALDATE searches are calendar dates in the server's own
            // zone. Search a superset and enforce exact UTC boundaries here.
            let messages = items.filter { item in
                (!unread || !item.seen) && item.date >= (query.after ?? .distantPast)
                    && item.date < (query.before ?? .distantFuture)
            }
            return IMAPPage(validity: generation, messages: messages, next: ids.count > limit ? batch.last : nil)
        }
    }

    func unread(folder: String) async throws -> Int {
        try require("mail.list")
        return try await connected { wire in
            _ = try await wire.select(folder)
            let query = try IMAPSearch(beforeUID: nil, unread: true, sender: nil, keyword: nil,
                                       after: nil, before: nil, limit: 50)
            return try await wire.search(query).count
        }
    }

    func message(_ ref: IMAPReference) async throws -> IMAPMessage {
        try require("mail.list", "mail.body", "mail.organize", "mail.trash", "mail.draft", "mail.attachment")
        return try await connected { wire in
            _ = try await wire.select(ref.folder, validity: ref.validity)
            return try await wire.checked(ref, namespace: namespace)
        }
    }

    /// Raw bytes stay inside the trusted MIME reader. Display, attachments
    /// and outbound model data are independently authorized at projection.
    func content(_ ref: IMAPReference, version: String) async throws -> Data {
        try require("mail.body", "mail.draft", "mail.attachment")
        return try await connected { wire in
            _ = try await wire.select(ref.folder, validity: ref.validity)
            let item = try await wire.checked(ref, namespace: namespace, version: version)
            if !session.route.scopes.contains("mail.body") {
                let attachment = session.route.scopes.contains("mail.attachment")
                    && ["attachments","attachmentpreview","attachmentsave"].contains(session.route.operation)
                let draft = session.route.scopes.contains("mail.draft") && item.draft
                    && ["reopen","draft"].contains(session.route.operation)
                guard attachment || draft else { throw ComponentAdapterError.denied }
            }
            return try await wire.body(item, namespace: namespace)
        }
    }
}

extension IMAPFrame {
    // Server may emit UID after the literal, and may reorder requested fields.
    // Never parse attributes out of the literal itself or arbitrary text.
    func fetched(refs: [IMAPReference], namespace: String, body: Bool) throws -> IMAPMessage {
        let invalid = ComponentAdapterError.invalid
        guard let literal, let match = line.uppercased().wholeMatch(of: /\* [1-9][0-9]* FETCH \((.*)/),
              tail.hasSuffix(")") else { throw invalid }
        let head = String(match.1)
        let section = body ? /BODY\[\] $/ : /BODY\[HEADER\.FIELDS \([A-Z\- ]+\)\] $/
        guard let marker = head.firstMatch(of: section) else { throw invalid }
        let text = String(head[..<marker.range.lowerBound]) + tail.dropLast().uppercased()
        let (uid,flags,date,octets) = try Self.attributes(text)
        guard let size = octets, let ref = refs.first(where: { $0.uid == uid }) else { throw invalid }
        let stable = flags.subtracting(["\\RECENT"]).sorted()
        let version = try TaskBasis.fingerprint([namespace, TaskBasis.fingerprint(ref), String(size),
                                                 String(date.timeIntervalSince1970), TaskBasis.fingerprint(stable)])
        return IMAPMessage(ref: ref, headers: body ? Data() : literal, date: date, size: size,
                           seen: flags.contains("\\SEEN"), starred: flags.contains("\\FLAGGED"),
                           draft: flags.contains("\\DRAFT"), version: version)
    }

    static func attributes(_ text: String) throws -> (UInt32, Set<String>, Date, Int?) {
        let invalid = ComponentAdapterError.invalid
        var remaining = text[...]
        var uid: UInt32?
        var flags: Set<String>?
        var date: Date?
        var size: Int?
        while !remaining.isEmpty {
            if remaining.first == " " {
                remaining.removeFirst()
            } else if uid == nil, let field = remaining.prefixMatch(of: /UID ([1-9][0-9]*)/) {
                uid = UInt32(field.1)
                guard uid != nil else { throw invalid }
                remaining = remaining[field.range.upperBound...]
            } else if flags == nil, let field = remaining.prefixMatch(of: /FLAGS \(([^()]*)\)/) {
                flags = Set(field.1.split(separator: " ").map(String.init))
                remaining = remaining[field.range.upperBound...]
            } else if size == nil, let field = remaining.prefixMatch(of: /RFC822\.SIZE ([0-9]+)/) {
                size = Int(field.1)
                guard size != nil else { throw invalid }
                remaining = remaining[field.range.upperBound...]
            } else if date == nil, let field = remaining.prefixMatch(of: /INTERNALDATE "([^"]{1,40})"/) {
                date = IMAPSearch.formatter("d-MMM-yyyy HH:mm:ss Z").date(from: String(field.1).trimmingCharacters(in: .whitespaces))
                guard date != nil else { throw invalid }
                remaining = remaining[field.range.upperBound...]
            } else { throw invalid }
        }
        guard let uid, let flags, let date else { throw invalid }
        guard !flags.contains("\\DELETED") else { throw ComponentAdapterError.conflict }
        return (uid,flags,date,size)
    }
}

extension IMAPMessage {
    // Do not infer conversations from subject or display names.
    static func messageID(_ headers: Data, field: String = "message-id") -> String? {
        let lines = String(decoding: headers.prefix(65536), as: UTF8.self)
            .replacingOccurrences(of: "\r\n\t", with: " ").replacingOccurrences(of: "\r\n ", with: " ")
            .components(separatedBy: "\r\n").prefix(while: { !$0.isEmpty })
        let values = lines.filter { $0.lowercased().hasPrefix(field + ":") }
        guard values.count == 1 else { return nil }
        let value = values[0].dropFirst(field.count + 1).trimmingCharacters(in: .whitespaces)
        guard let id = value.split(whereSeparator: \.isWhitespace).first,
              id.wholeMatch(of: /<[a-zA-Z0-9._%+=\-]+@[a-zA-Z0-9.\-]+>/) != nil, id.utf8.count <= 256,
              field != "message-id" || value == id else { return nil }
        return String(id)
    }

    var rootID: String? {
        Self.messageID(headers, field: "references") ?? Self.messageID(headers, field: "in-reply-to")
            ?? Self.messageID(headers)
    }
}

extension IMAPClient {
    func thread(_ ref: IMAPReference, version: String) async throws -> [IMAPMessage] {
        try require("mail.list")
        return try await connected { wire in
            try await wire.select(ref.folder, validity: ref.validity)
            let message = try await wire.checked(ref, namespace: namespace, version: version)
            guard let root = message.rootID else { throw ComponentAdapterError.unavailable }
            let matches = try await wire.related(to: root)
            guard matches.count <= 50, matches.contains(ref.uid) else { throw ComponentAdapterError.unavailable }
            let refs = matches.map { IMAPReference(folder: ref.folder, validity: ref.validity, uid: $0) }
            let items = try await wire.fetch(refs, namespace: namespace).filter { $0.rootID == root }
            guard items.contains(where: { $0.version == version }) else { throw ComponentAdapterError.conflict }
            return items.sorted { $0.date < $1.date }
        }
    }
}
