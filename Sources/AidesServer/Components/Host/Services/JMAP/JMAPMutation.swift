import AidesCore
import Foundation

private enum JMAPPrecondition: Error { case mismatch }

extension JMAPClient {
    func renameMailbox(id: String, state: String, name: String) async throws -> CJ {
        guard action == "update", scopes.contains("mail.folderRename"), JMAPSession.validID(id),
              (1...255).contains(name.utf8.count), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.denied }
        return try await set(.mailbox, state: state, update: true, key: id, object: ["name": .string(name)]).0
    }

    func deleteMailbox(id: String, state: String) async throws -> CJ {
        guard action == "delete", scopes.contains("mail.folderDelete"), JMAPSession.validID(id)
        else { throw ComponentAdapterError.denied }
        let result = try await get(.mailbox, ids: nil,
            properties: ["id","parentId","role","totalEmails","myRights"])
        guard result["state"] == .string(state) else { throw ComponentAdapterError.conflict }
        guard let list = result["list"]?.arrayValue,
              let folder = list.first(where: { $0["id"] == .string(id) }),
              folder["role"] == .null, folder["totalEmails"] == .number(0),
              folder["myRights"]?["mayDelete"] == .bool(true),
              list.allSatisfy({ $0["parentId"] != nil && $0["parentId"] != .string(id) })
        else { throw ComponentAdapterError.denied }
        return try await set(.mailbox, state: state, update: false, key: id, object: [:], destroy: true).0
    }

    /// A mutation always consists of one approved change to a single object.
    /// Never permit destroy, arbitrary PatchObject paths or creation references.
    func updateEmail(id: String, state: String, patch: [String:CJ]) async throws -> CJ {
        guard action == "update", !scopes.isDisjoint(with: ["mail.organize", "mail.trash"]),
              JMAPSession.validID(id), (1...64).contains(patch.count)
        else { throw ComponentAdapterError.denied }
        for (path, value) in patch {
            let prefix = "mailboxIds/"
            switch path {
            case "keywords/$seen", "keywords/$flagged":
                guard scopes.contains("mail.organize") else { throw ComponentAdapterError.denied }
            case "mailboxIds":
                guard Self.mailboxes(value) else { throw ComponentAdapterError.denied }
                continue
            default:
                guard patch["mailboxIds"] == nil, path.hasPrefix(prefix),
                      JMAPSession.validID(String(path.dropFirst(prefix.count)))
                else { throw ComponentAdapterError.denied }
            }
            guard value == .bool(true) || value == .null else { throw ComponentAdapterError.denied }
        }
        let result = try await set(.email, state: state, update: true, key: id, object: patch)
        return result.0
    }

    static func mailboxes(_ value: CJ?) -> Bool {
        guard let map = value?.objectValue, (1...64).contains(map.count) else { return false }
        return map.allSatisfy { JMAPSession.validID($0.key) && $0.value == .bool(true) }
    }

    private func mutate<T: Sendable>(url: URL, body: Data, type: String,
                                     decode: (CJ) throws -> T) async throws -> T {
        guard service.writable, let session, session.route.action == action, session.route.scopes == scopes else {
            throw ComponentAdapterError.denied
        }
        let headers = ["Authorization": try await authorization(), "Content-Type": type]
        try await session.beginSpecializedMutation()
        do {
            let response = try await transport.send(service.endpoint, url: url, method: "POST",
                headers: headers, body: body, beforeWrite: {
                    // A pause or revocation during TLS setup is conclusive:
                    // not even the request headers have left this host.
                    do { try await check() }
                    catch {
                        session.rejectSpecializedMutation()
                        throw error
                    }
                })
            try await check()
            switch response.status {
            case 400, 401, 403, 404, 413, 415: throw JMAPError.rejected
            case 409, 412: throw JMAPPrecondition.mismatch
            case 429: throw JMAPError.rateLimited(response.retryAfter)
            default: break
            }
            let result = try decode(JMAPSession.json(response, status: url == service.api ? 200 : 201))
            try await check()
            return result
        } catch let error as JMAPError {
            session.rejectSpecializedMutation()
            throw error
        } catch JMAPPrecondition.mismatch {
            session.rejectSpecializedMutation()
            throw ComponentAdapterError.conflict
        } catch {
            guard session.possibleMutation else { throw error }
            session.uncertainSpecializedMutation()
            throw ComponentAdapterError.unknown
        }
    }

    private func set(_ kind: JMAPKind, state: String, update: Bool, key: String,
                         object: [String:CJ], destroy: Bool = false, filing: [String:CJ]? = nil) async throws -> (CJ, Bool) {
        guard Self.state(.string(state)), (service.limits["maxObjectsInSet"]?.intValue ?? 1) > 0,
              (service.limits["maxCallsInRequest"]?.intValue ?? 1) > 0 else { throw ComponentAdapterError.invalid }
        let method = CJ.string(kind.rawValue + "/set")
        var args: [String:CJ] = [
            "accountId": .string(service.accountID), "ifInState": .string(state),
            update ? "update" : "create": .object([key: .object(object)])
        ]
        if destroy {
            guard kind == .mailbox && !update else { throw ComponentAdapterError.denied }
            args["create"] = nil
            args["destroy"] = .array([.string(key)])
            args["onDestroyRemoveEmails"] = .bool(false)
        }
        if let filing { args["onSuccessUpdateEmail"] = .object(["#" + key: .object(filing)]) }
        let call = CJ.array([method, .object(args), .string("c0")])
        let data = try envelope([call], submission: kind.submission)
        return try await mutate(url: service.api, body: data, type: "application/json") { doc in
            guard let rows = doc["methodResponses"]?.arrayValue, let first = rows.first?.arrayValue,
                  first.count == 3, first[2] == .string("c0"), rows.count == 1 || (rows.count == 2 && filing != nil)
            else { throw ComponentAdapterError.unknown }
            if first[0] == .string("error"), rows.count == 1 {
                switch first[1]["type"] {
                case .string("stateMismatch"): throw JMAPPrecondition.mismatch
                case .string("rateLimit"): throw JMAPError.rateLimited(nil)
                case .string("invalidArguments"), .string("accountReadOnly"), .string("forbidden"),
                     .string("accountNotFound"), .string("unknownMethod"): throw JMAPError.rejected
                default: throw ComponentAdapterError.unknown
                }
            }
            guard first[0] == method, first[1]["accountId"] == .string(service.accountID)
            else { throw ComponentAdapterError.unknown }
            let success = try Self.receipt(first[1], key: key, update: update, destroy: destroy)
            if !success {
                guard rows.count == 1 else { throw ComponentAdapterError.unknown }
                throw JMAPError.rejected
            }
            guard first[1]["oldState"] == .string(state), Self.state(first[1]["newState"]) else {
                throw ComponentAdapterError.unknown
            }
            if rows.count == 1 { return (first[1], false) }
            guard let row = rows[1].arrayValue, row.count == 3, row[2] == .string("c0"),
                  let email = object["emailId"]?.stringValue else { throw ComponentAdapterError.unknown }
            if row[0] == .string("error") { return (first[1], false) }
            guard row[0] == .string("Email/set"), row[1]["accountId"] == .string(service.accountID) else {
                throw ComponentAdapterError.unknown
            }
            return try (first[1], Self.receipt(row[1], key: email, update: true))
        }
    }

    private static func receipt(_ row: CJ, key: String, update: Bool, destroy: Bool = false) throws -> Bool {
        let ok = update ? "updated" : "created"
        let failure = destroy ? "notDestroyed" : update ? "notUpdated" : "notCreated"
        let fields = ["created","updated","destroyed","notCreated","notUpdated","notDestroyed"]
        let nonempty = fields.filter { field in
            guard let item = row[field] else { return false }
            return item != .null && item != .object([:]) && item != .array([])
        }
        if destroy && nonempty == ["destroyed"] && row["destroyed"] == .array([.string(key)]) { return true }
        guard nonempty.count == 1, let name = nonempty.first, let map = row[name]?.objectValue,
              map.count == 1, let item = map[key] else { throw ComponentAdapterError.unknown }
        if name == failure, let error = item["type"]?.stringValue, !error.isEmpty {
            guard !error.hasPrefix("server") else { throw ComponentAdapterError.unknown }
            return false
        }
        guard !destroy && name == ok else { throw ComponentAdapterError.unknown }
        if update {
            guard item == .null || item.objectValue != nil else { throw ComponentAdapterError.unknown }
        } else {
            guard let id = item["id"]?.stringValue, JMAPSession.validID(id) else { throw ComponentAdapterError.unknown }
        }
        return true
    }
}

struct JMAPSubmission: Sendable {
    let id: String
    let filed: Bool
}

extension JMAPClient {
    func createDraft(state: String, email: [String:CJ]) async throws -> CJ {
        guard action == "create", scopes.contains("mail.draft") else { throw ComponentAdapterError.denied }
        try validateDraft(email)
        return try await set(.email, state: state, update: false, key: "draft", object: email).0
    }

    func submit(emailID: String, identityID: String, state: String,
                draftMailbox: String, sentMailbox: String) async throws -> JMAPSubmission {
        guard action == "send", scopes.contains("mail.send"), service.canSubmit,
              [emailID,identityID,draftMailbox,sentMailbox].allSatisfy(JMAPSession.validID),
              draftMailbox != sentMailbox else { throw ComponentAdapterError.denied }
        let (result, filed) = try await set(.emailSubmission, state: state, update: false, key: "send",
            object: ["emailId":.string(emailID), "identityId":.string(identityID)],
            filing: ["keywords/$draft":.null, "mailboxIds/" + draftMailbox:.null,
                     "mailboxIds/" + sentMailbox:.bool(true)])
        guard let id = result["created"]?["send"]?["id"]?.stringValue else { throw ComponentAdapterError.unknown }
        return JMAPSubmission(id: id, filed: filed)
    }
}

extension JMAPClient {
    func upload(_ data: Data) async throws -> CJ {
        guard scopes.contains("mail.attachment"), action == "create" else { throw ComponentAdapterError.denied }
        guard data.count <= min(ServiceTransport.maximum, service.limits["maxSizeUpload"]?.intValue ?? ServiceTransport.maximum)
        else { throw ComponentAdapterError.limit }
        return try await mutate(url: service.upload, body: data, type: "application/octet-stream") { result in
            guard result["accountId"] == .string(service.accountID), result["size"]?.intValue == data.count,
                  let blob = result["blobId"]?.stringValue, JMAPSession.validID(blob),
                  result["type"] == .string("application/octet-stream")
            else { throw ComponentAdapterError.unknown }
            return result
        }
    }
}
