import Foundation
import os

enum SMTPStatus: String, Codable, Sendable { case accepted, rejected, unknown }

/// Persist only numeric evidence in the account-scoped submission journal.
/// An accepted envelope address has no delivery guarantee, even after DATA.
struct SMTPReceipt: Codable, Sendable {
    var status: SMTPStatus = .unknown
    var recipients: [Int?]
    var code: Int?

    static func read(_ record: MailSubmission) -> Self? {
        guard let value = record.submission, value.hasPrefix("smtp:"),
              let result = try? JSONDecoder().decode(Self.self, from: Data(value.dropFirst(5).utf8)),
              result.status.rawValue == record.status else { return nil }
        return result
    }

    fileprivate func save(_ reserved: MailSubmission, _ request: HostRequest) async throws {
        var row = reserved
        row.status = status.rawValue
        row.submission = "smtp:" + String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        _ = try await row.record(request)
    }
}

enum SMTPClient {
    static func endpoint(_ account: HostAccount) throws -> ServiceEndpoint {
        guard account.entry == account.declaration, account.method == "appPassword", !account.expired,
              account.scopes.contains("mail.send") else { throw ComponentAdapterError.denied }
        let address = try MailCompose.address(account.subject)
        let domain = String(address.split(separator:"@")[1]).lowercased()
        switch (account.declaration, account.origin) {
        case ("icloudsmtp", "https://smtp.mail.me.com"):
            let url = "smtp+starttls://smtp.mail.me.com:587"
            guard account.endpoint == nil || account.endpoint == url, !account.privateNetwork,
                  ["icloud.com","me.com","mac.com"].contains(domain) else { throw ComponentAdapterError.denied }
            return try ServiceEndpoint(official:url)
        case ("smtp", "https://smtp.invalid"):
            guard let value = account.endpoint else { throw ComponentAdapterError.denied }
            let peer = try ServiceEndpoint(bound:value, privateNetwork:account.privateNetwork)
            let restricted = ["gmail.com","googlemail.com","google.com","googleapis.com","googleusercontent.com",
                              "icloud.com","me.com","mac.com"]
            guard ["smtps", "smtp+starttls"].contains(peer.scheme),
                  !restricted.contains(where: { peer.host == $0 || peer.host.hasSuffix("." + $0)
                      || domain == $0 || domain.hasSuffix("." + $0) }) else { throw ComponentAdapterError.denied }
            return peer
        default: throw ComponentAdapterError.denied
        }
    }

    static func probe(_ stream: ServiceMailStream, user: String, password: String, greeting: Bool,
                      check: @escaping () async throws -> Void) async throws {
        let auth = Data(("\0" + user + "\0" + password).utf8).base64EncodedString()
        guard auth.utf8.count <= 12288 else { throw ComponentAdapterError.limit }
        try await SMTPAuthentication(stream:stream, check:check).authenticate(auth, greeting:greeting)
    }

    /// M7 has already verified draft version, identity, references, attachment
    /// grants and the review. Bind the bytes again to this exact dispatch.
    static func submit(_ session: ServiceSession, mail: MailCompose, files: [SMTPAttachment] = [],
                       key: String, reply: IMAPReply? = nil) async throws -> SMTPReceipt {
        let request = session.request, route = session.route, account = try session.principal()
        guard case .specialized = route.endpoint, request.capability == "service", request.caller == "view",
              route.action == "send", request.action == "send", route.operation == "send",
              request.operation["id"] == .string("send"), account.declaration == route.profile,
              route.profile == request.profile, account.origin == route.origin,
              (mail.fields["source"] == "") == (reply == nil),
              route.scopes.contains("mail.send"), files.isEmpty || route.scopes.contains("mail.attachment"),
              try TaskBasis.fingerprint(MailCompose(request.input,sending:true).fields) == TaskBasis.fingerprint(mail.fields)
        else { throw ComponentAdapterError.denied }
        let target = try endpoint(account)
        let message = try SMTPMessage(mail:mail, sender:account.subject, files:files, parent:reply?.proof.messageID)
        let scope = try MailStorage.scope(session)
        guard let draft = await request.store.snapshot().components.mail?.remote[key], draft.scope == scope
        else { throw ComponentAdapterError.conflict }
        try await reply?.verify()
        let secret = try await request.accountSecret(account, requiring:route.scopes)
        let auth = Data(("\0" + account.subject + "\0" + secret).utf8).base64EncodedString()
        guard auth.utf8.count <= 12288 else { throw ComponentAdapterError.limit }

        let row = MailSubmission(operation:request.id, scope:scope, key:key, email:message.messageID,
            identity:"", baseline:draft.digest, blob:ComponentAdapterHost.digest(message.data), sent:"", drafts:"", replyID:reply?.proof.id)
        let reserved = try await row.reserve(request)
        let evidence = OSAllocatedUnfairLock(initialState:SMTPReceipt(recipients:Array(repeating:nil,count:message.envelope.count)))
        do {
            try await session.check()
            try await reply?.reader.session.check()
            try await session.transport.mail(target, timeout:120) { stream in
                let wire = SMTPWire(stream:stream, session:session, reservation:reserved, evidence:evidence, incoming:reply?.reader.session)
                try await SMTPAuthentication(stream:stream, check:wire.check).authenticate(auth, greeting:target.scheme == "smtps")
                try await session.beginSpecializedMutation()
                try await wire.send(message)
                // A failed QUIT or close cannot erase a definitive DATA reply.
                try? await stream.write(Data("QUIT\r\n".utf8))
            }
        } catch {
            if !session.possibleMutation {
                var denied = evidence.withLock { $0 }
                denied.status = .rejected
                try await denied.save(reserved, request)
                throw error
            }
        }
        let result = evidence.withLock { $0 }
        switch result.status {
        case .rejected: session.rejectSpecializedMutation()
        case .unknown: session.uncertainSpecializedMutation()
        case .accepted: break
        }
        try await result.save(reserved, request)
        if result.status == .unknown { throw ComponentAdapterError.unknown }
        try await session.check()
        return result
    }
}

private struct SMTPWire {
    let stream: ServiceMailStream
    let session: ServiceSession
    let reservation: MailSubmission
    let evidence: OSAllocatedUnfairLock<SMTPReceipt>

    let incoming: ServiceSession?

    func check() async throws {
        try await session.check()
        try await incoming?.check()
        let state = await session.request.store.snapshot()
        guard try !session.principal().expired,
              let draft = state.components.mail?.remote[reservation.key],
              draft.scope == reservation.scope, draft.digest == reservation.baseline,
              state.components.mail?.submissions[reservation.operation]?.sequence == reservation.sequence
        else { throw ComponentAdapterError.conflict }
    }

    private func command(_ line: String) async throws -> Int {
        try await SMTPAuthentication(stream:stream, check:check).command(line)
    }

    private func finish(_ status: SMTPStatus, _ code: Int) {
        evidence.withLock {
            $0.code = code
            $0.status = status
        }
    }

    func send(_ message: SMTPMessage) async throws {
        let start = try await command("MAIL FROM:<" + message.sender + ">")
        if start >= 400 { return finish(.rejected,start) }
        guard start == 250 else { throw ServiceTransportError.response }
        var accepted = false
        for (index, recipient) in message.envelope.enumerated() {
            let code = try await command("RCPT TO:<" + recipient + ">")
            evidence.withLock { $0.recipients[index] = code }
            if code == 421 { return finish(.rejected,code) }
            if code == 250 || code == 251 { accepted = true }
            else if code < 400 { throw ServiceTransportError.response }
        }
        guard accepted else {
            evidence.withLock { $0.status = .rejected }
            return
        }
        let ready = try await command("DATA")
        if ready >= 400 { return finish(.rejected,ready) }
        guard ready == 354 else { throw ServiceTransportError.response }
        // Bound how much can be queued between revocation checks. Never
        // transmit the terminator after losing the lease or draft revision.
        for offset in stride(from:0, to:message.data.count, by:1 << 20) {
            try await check()
            try await stream.write(message.data[offset..<min(offset + (1 << 20), message.data.count)])
        }
        let final = try await command(".")
        if final == 250 { finish(.accepted,final) }
        else if final >= 400 { finish(.rejected,final) }
        else { finish(.unknown,final) }
    }
}

/// Reuse the TLS-only greeting and AUTH parser without creating a submission
/// reservation or exposing any envelope or message commands to a probe.
private struct SMTPAuthentication {
    let stream: ServiceMailStream
    let check: () async throws -> Void

    func command(_ line: String) async throws -> Int {
        try await check()
        try await stream.write(Data((line + "\r\n").utf8))
        return try await reply().code
    }

    /// RFC 5321 §4.2. Never accept an unfinished multiline reply, a changed
    /// code or a code prefix inside a longer token. No raw text in receipts.
    private func reply() async throws -> (code:Int, lines:[String]) {
        var lines = [String]()
        var expected: Int?
        for _ in 0..<64 {
            let bytes = try await stream.readLine(limit:510)
            let prefix = bytes.prefix(3)
            guard prefix.count == 3, prefix.allSatisfy({ (48...57).contains($0) }),
                  let code = Int(String(decoding:prefix,as:UTF8.self)), (200...599).contains(code),
                  expected == nil || expected == code, bytes.count == 3 || bytes[3] == 32 || bytes[3] == 45,
                  bytes.dropFirst(4).allSatisfy({ $0 == 9 || (32...126).contains($0) })
            else { throw ServiceTransportError.response }
            expected = code
            lines.append(String(decoding:bytes.dropFirst(4),as:UTF8.self))
            if bytes.count == 3 || bytes[3] == 32 { return (code,lines) }
        }
        throw ServiceTransportError.limit
    }

    func authenticate(_ auth: String, greeting: Bool) async throws {
        if greeting { guard try await reply().code == 220 else { throw ServiceTransportError.response } }
        // STARTTLS capabilities from before TLS are deliberately unavailable.
        try await stream.write(Data("EHLO [127.0.0.1]\r\n".utf8))
        let response = try await reply()
        guard response.code == 250, response.lines.dropFirst().contains(where: {
            let words = $0.uppercased().split(separator:" ")
            return words.first == "AUTH" && words.dropFirst().contains("PLAIN")
        }) else { throw ComponentAdapterError.unavailable }
        let result: Int
        if auth.utf8.count + 13 <= 512 {
            result = try await command("AUTH PLAIN " + auth)
        } else {
            guard try await command("AUTH PLAIN") == 334 else { throw ComponentAdapterError.denied }
            result = try await command(auth)
        }
        guard result == 235 else { throw ComponentAdapterError.denied }
    }
}
