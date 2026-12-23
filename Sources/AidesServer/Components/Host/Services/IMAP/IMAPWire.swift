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
    private let session: ServiceSession?
    private let check: () async throws -> Void
    private var sequence = 0
    private var capabilities = Set<String>()
    private var selected: UInt32?
    private var rev2: Bool { capabilities.contains("IMAP4REV2") && !capabilities.contains("IMAP4REV1") }

    init(_ stream: ServiceMailStream, session: ServiceSession) {
        self.stream = stream
        self.session = session
        check = {
            try await session.check()
            guard try !session.principal().expired else { throw ComponentAdapterError.denied }
        }
    }

    private init(_ stream: ServiceMailStream, check: @escaping () async throws -> Void) {
        self.stream = stream
        session = nil
        self.check = check
    }

    /// No mailbox or mutation handle escapes the management-only login.
    static func probe(_ stream: ServiceMailStream, user: String, password: String,
                      check: @escaping () async throws -> Void) async throws {
        try await IMAPWire(stream, check: check).authenticate(user: user, password: password)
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

    private func command(_ text: String, literalLimit: Int = 0, continuations: [Data] = [],
                         lineLimit: Int = 8192) async throws -> [IMAPFrame] {
        try await check()
        sequence += 1
        guard sequence <= 64, text.utf8.count <= 8000, !text.contains(where: \.isNewline)
        else { throw ComponentAdapterError.limit }
        let tag = "A\(sequence)"
        try await stream.write(Data("\(tag) \(text)\r\n".utf8))
        var rows = [IMAPFrame]()
        var pending = continuations[...]
        var bytes = 0
        while rows.count <= 1024 {
            let head = try await line(limit: lineLimit)
            bytes += head.utf8.count
            guard bytes <= 2 << 20 else { throw ComponentAdapterError.limit }
            if head == "+" || head.hasPrefix("+ ") {
                guard let data = pending.popFirst() else { throw ComponentAdapterError.invalid }
                try await check()
                try await stream.write(data + Data("\r\n".utf8))
                continue
            }
            let words = head.split(separator: " ", maxSplits: 2)
            guard words.count >= 2 else { throw ComponentAdapterError.invalid }
            if let selected, let code = IMAPFrame(line: head, literal: nil, tail: "").code("UIDVALIDITY"),
               code != [String(selected)] { throw ComponentAdapterError.conflict }
            if words[0] == tag {
                try await check()
                if ["NO", "BAD"].contains(words[1].uppercased()) {
                    if rows.contains(where: { $0.code("COPYUID") != nil || $0.code("APPENDUID") != nil }) {
                        throw ComponentAdapterError.unknown
                    }
                    if words[1].uppercased() == "NO", words.count == 3,
                       text == "AUTHENTICATE PLAIN" || text.hasPrefix("LOGIN "),
                       let code = words[2].split(separator:" ").first?.uppercased(),
                       ["[AUTHENTICATIONFAILED]","[AUTHORIZATIONFAILED]"].contains(code) {
                        try await stopRejectedSyncs()
                        throw ComponentAdapterError.denied
                    }
                    throw IMAPError.rejected
                }
                guard words[1].uppercased() == "OK", pending.isEmpty else { throw ComponentAdapterError.invalid }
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

    /// A typed login refusal invalidates the authority for automatic
    /// refreshes across this principal's Areas. It does not confirm remote
    /// revocation. Preserve the connection for rotation or disconnection.
    /// Timeouts, temporary refusals and individual mailbox errors never enter.
    private func stopRejectedSyncs() async throws {
        guard let session else { return }
        let principal = try session.principal()
        try await session.request.store.update { state in
            try session.request.checkConnectionLease(in: state)
            guard state.components.connections[principal.id] == (try CJ.encoding(principal)) else {
                throw ComponentAdapterError.denied
            }
            let affected = Set(state.components.settings.compactMap { binding, settings in
                settings["connection"]?.uuid == principal.id ? binding : nil
            })
            guard state.components.rules.values.contains(where: {
                $0["network"] == .bool(true) && $0["enabled"] == .bool(true) &&
                    $0["binding"]?.uuid.map(affected.contains) == true
            }) else { return }
            for binding in affected { state.retireSyncs(binding:binding) }
            state.automationChanged()
        }
    }

    private func discover() async throws {
        let rows = try await command("CAPABILITY")
        let data = rows.filter { $0.line.uppercased().hasPrefix("* CAPABILITY ") }
        guard data.count == 1 else { throw ComponentAdapterError.invalid }
        capabilities = Set(data[0].line.uppercased().split(separator: " ").dropFirst(2).map(String.init))
        guard !capabilities.contains("X-GM-EXT-1") else { throw ComponentAdapterError.denied }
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
            _ = try await command("AUTHENTICATE PLAIN", continuations: [payload])
        } else {
            guard !capabilities.contains("LOGINDISABLED") else { throw ComponentAdapterError.unavailable }
            _ = try await command("LOGIN \(quote(user)) \(quote(password))")
        }
        try await discover()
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

extension IMAPWire {
    @discardableResult
    func select(_ folder: String, validity: UInt32? = nil, writing: Bool = false) async throws -> UInt32 {
        selected = nil
        let mode = writing ? "SELECT" : "EXAMINE"
        let rows = try await command("\(mode) \(quote(folder, utf8: rev2))")
        let values = rows.compactMap { $0.code("UIDVALIDITY") }
        guard values.count == 1, values[0].count == 1, let current = UInt32(values[0][0]), current > 0,
              !rows.contains(where: { $0.line.uppercased().hasPrefix("* NO [UIDNOTSTICKY]") })
        else { throw ComponentAdapterError.unavailable }
        guard validity == nil || validity == current else { throw ComponentAdapterError.conflict }
        if writing, rows.last?.code("READ-WRITE") == nil { throw ComponentAdapterError.denied }
        selected = current
        return current
    }

    func search(_ query: IMAPSearch) async throws -> [UInt32] {
        var terms = ["UNDELETED"]
        if query.unread { terms.append("UNSEEN") }
        if let bound = query.beforeUID {
            guard bound > 1 else { return [] }
            terms.append("UID 1:\(bound - 1)")
        }
        let format = IMAPSearch.formatter("dd-MMM-yyyy")
        if let start = query.after { terms.append("SINCE " + format.string(from: start.addingTimeInterval(-86400))) }
        if let end = query.before { terms.append("BEFORE " + format.string(from: end.addingTimeInterval(86400))) }
        // IMAP4rev1 needs a literal for non-ASCII strings. A synchronized
        // continuation may contain further quoted terms but never raw input.
        var payloads = [Data]()
        for (key, value) in [("FROM", query.sender), ("SUBJECT", query.keyword)] {
            guard let value else { continue }
            let quoted = try quote(value, utf8: true)
            let literal = !rev2 && !value.utf8.allSatisfy({ $0 < 128 })
            let term = key + " " + (literal ? "{\(value.utf8.count)}" : quoted)
            if payloads.isEmpty { terms.append(term) }
            else { payloads[payloads.count - 1].append(contentsOf: (" " + term).utf8) }
            if literal { payloads.append(Data(value.utf8)) }
        }
        if !payloads.isEmpty { terms.insert("CHARSET UTF-8", at: 0) }
        return try await search(terms.joined(separator: " "), before: query.beforeUID, payloads: payloads)
    }

    func absent(_ ref: IMAPReference) async throws -> Bool {
        try await search("UID \(ref.uid)").isEmpty
    }

    private func search(_ criteria: String, before: UInt32? = nil, payloads: [Data] = []) async throws -> [UInt32] {
        let rows = try await command("UID SEARCH " + criteria, continuations: payloads, lineLimit: 1 << 20)
        let found = rows.map { $0.line.uppercased() }.filter {
            $0 == "* SEARCH" || $0.hasPrefix("* SEARCH ") || $0.hasPrefix("* ESEARCH ")
        }
        guard found.count == 1 else { throw ComponentAdapterError.invalid }
        var uids = Set<UInt32>()
        func add(_ value: UInt32) throws {
            guard value > 0, before == nil || value < (before ?? 0), uids.insert(value).inserted
            else { throw ComponentAdapterError.invalid }
            guard uids.count <= 100_000 else { throw ComponentAdapterError.limit }
        }
        let extended = "* ESEARCH (TAG \"A\(sequence)\") UID"
        let line = found[0]
        if line == extended { return [] }
        if line.hasPrefix(extended + " ALL ") {
            for part in line.dropFirst(extended.count + 5).split(separator: ",") {
                let ends = part.split(separator: ":", omittingEmptySubsequences: false)
                guard (1...2).contains(ends.count), let a = UInt32(ends[0]), let b = UInt32(ends[ends.count - 1])
                else { throw ComponentAdapterError.invalid }
                for value in min(a,b)...max(a,b) { try add(value) }
            }
        } else {
            guard line.hasPrefix("* SEARCH") else { throw ComponentAdapterError.invalid }
            for token in line.split(separator: " ").dropFirst(2) {
                guard let number = UInt32(token) else { throw ComponentAdapterError.invalid }
                try add(number)
            }
        }
        return uids.sorted(by: >)
    }

    /// EXAMINE once for both projections. No headers, literals or body.
    func inboxStatistics(_ plan: MailStatistics) async throws -> [SyncChange] {
        _ = try await select("INBOX")
        let unread = try await search("UNDELETED UNSEEN").count
        let ids = try await search("UNDELETED")
        var changes: [SyncChange] = [.upsert("inbox",.int(unread))]
        guard !ids.isEmpty else { return try changes + plan.changes([],partial:false) }
        let wanted = ids.prefix(50)
        let batch = wanted.map(String.init).joined(separator:",")
        let frames = try await command("UID FETCH \(batch) (UID FLAGS INTERNALDATE)")
        var found = Set<UInt32>()
        var items = [MailStatistics.Item]()
        for frame in frames {
            guard let match = frame.line.uppercased().wholeMatch(of:/\* [1-9][0-9]* FETCH \((.*)\)/) else { continue }
            let (uid,flags,date,_) = try IMAPFrame.attributes(String(match.1))
            guard wanted.contains(uid), found.insert(uid).inserted else { throw ComponentAdapterError.conflict }
            items.append(.init(starred:flags.contains("\\FLAGGED"),unread:!flags.contains("\\SEEN"),received:date))
        }
        changes += try plan.changes(items,partial:items.count < ids.count)
        return changes
    }

    func fetch(_ refs: [IMAPReference], namespace: String) async throws -> [IMAPMessage] {
        if refs.isEmpty { return [] }
        guard refs.count <= 50, refs.allSatisfy({ $0.uid > 0 }) else { throw ComponentAdapterError.invalid }
        let ids = refs.map { String($0.uid) }.joined(separator: ",")
        let fields = "FROM TO CC REPLY-TO SUBJECT MESSAGE-ID IN-REPLY-TO REFERENCES DATE"
        let rows = try await command("UID FETCH \(ids) (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (\(fields))])",
                                     literalLimit: 65536)
        var items = [UInt32:IMAPMessage]()
        for row in rows where row.literal != nil {
            let item = try row.fetched(refs: refs, namespace: namespace, body: false)
            guard items.updateValue(item, forKey: item.ref.uid) == nil else { throw ComponentAdapterError.invalid }
        }
        return refs.compactMap { items[$0.uid] }
    }

    func checked(_ ref: IMAPReference, namespace: String, version: String? = nil) async throws -> IMAPMessage {
        guard let item = try await fetch([ref], namespace: namespace).first,
              version == nil || version == item.version else { throw ComponentAdapterError.conflict }
        return item
    }

    func body(_ item: IMAPMessage, namespace: String) async throws -> Data {
        guard (1...(12 << 20)).contains(item.size) else { throw ComponentAdapterError.limit }
        let rows = try await command("UID FETCH \(item.ref.uid) (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[])",
                                     literalLimit: item.size)
        let found = rows.filter { $0.literal != nil }
        guard found.count == 1, let bytes = found[0].literal, bytes.count == item.size,
              try found[0].fetched(refs: [item.ref], namespace: namespace, body: true).version == item.version
        else { throw ComponentAdapterError.conflict }
        return bytes
    }
}

extension IMAPWire {
    func related(to messageID: String) async throws -> [UInt32] {
        let key = try quote(messageID)
        return try await search("UNDELETED OR HEADER MESSAGE-ID \(key) OR HEADER REFERENCES \(key) HEADER IN-REPLY-TO \(key)")
    }
}

extension IMAPWire {
    private func write(_ text: String, continuation: Data? = nil) async throws -> [IMAPFrame] {
        guard let session, SyncBudget.current == nil else { throw ComponentAdapterError.denied }
        try await session.beginSpecializedMutation()
        do {
            return try await command(text, continuations: continuation.map { [$0] } ?? [])
        } catch IMAPError.rejected {
            session.rejectSpecializedMutation()
            throw IMAPError.rejected
        }
    }

    func setFlag(_ ref: IMAPReference, flag: IMAPFlag, enabled: Bool) async throws {
        let name = flag == .seen ? "\\Seen" : "\\Flagged"
        _ = try await write("UID STORE \(ref.uid) \(enabled ? "+" : "-")FLAGS.SILENT (\(name))")
    }

    func move(_ ref: IMAPReference, destination: String, validity: UInt32) async throws -> IMAPReference {
        guard rev2 || (capabilities.contains("MOVE") && capabilities.contains("UIDPLUS"))
        else { throw ComponentAdapterError.unavailable }
        let result = try await write("UID MOVE \(ref.uid) \(quote(destination, utf8: rev2))")
        let mapping = result.compactMap { $0.code("COPYUID") }
        guard mapping.count == 1, mapping[0].count == 3, UInt32(mapping[0][0]) == validity,
              UInt32(mapping[0][1]) == ref.uid, let uid = UInt32(mapping[0][2]), uid > 0
        else { throw ComponentAdapterError.unknown }
        return IMAPReference(folder: destination, validity: validity, uid: uid)
    }
}

extension IMAPWire {
    func draftFolder(_ folder: String, validity: UInt32? = nil) async throws -> UInt32 {
        let boxes = try await folders()
        guard boxes.contains(where: { $0.name.utf8.elementsEqual(folder.utf8) && $0.role == "drafts" })
        else { throw ComponentAdapterError.denied }
        return try await select(folder, validity: validity)
    }

    func matches(_ id: String) async throws -> [UInt32] {
        try await search("HEADER MESSAGE-ID " + quote(id))
    }

    func append(_ folder: String, validity: UInt32, mime: Data) async throws -> IMAPReference {
        guard rev2 || capabilities.contains("UIDPLUS") else { throw ComponentAdapterError.unavailable }
        let name = try quote(folder, utf8: rev2)
        let rows = try await write("APPEND \(name) (\\Draft \\Seen) {\(mime.count)}", continuation: mime)
        guard let receipt = rows.last?.code("APPENDUID"), receipt.count == 2,
              UInt32(receipt[0]) == validity, let uid = UInt32(receipt[1]), uid > 0
        else { throw ComponentAdapterError.unknown }
        return IMAPReference(folder: folder, validity: validity, uid: uid)
    }
}
