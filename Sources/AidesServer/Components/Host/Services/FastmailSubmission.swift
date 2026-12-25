import AidesCore
import Foundation

extension FastmailReader {
    func submit() async throws -> CJ {
        let request = session.request
        let mail = try MailCompose(input,sending:true)
        let id = try refs.resolve("email",input.field("id"))
        let key = try draftKey(id), scope = try MailStorage.scope(session)
        guard let record = await request.store.snapshot().components.mail?.remote[key], record.scope == scope else {
            throw ComponentAdapterError.conflict
        }
        let token = try input.field("identity")
        let pin: MailIdentity = try refs.decode("identity",token)
        let baseline = try await client.get(.emailSubmission,ids:[],properties:["id"]).field("state")
        let boxes = try await mailboxes()
        let drafts = try draftFolder(boxes,sending:true), sent = try role("sent",in:boxes)
        guard boxes.first(where:{ $0["id"] == .string(sent) })?["myRights"]?["mayAddItems"] == .bool(true),
              pin.address == mail.fields["from"]
        else { throw ComponentAdapterError.conflict }
        let draft = try await readDraft(id,folder:drafts,version:input["version"])
        guard try TaskBasis.fingerprint(draft) == record.digest else { throw ComponentAdapterError.conflict }
        let approved = try await unpack(draft,source:record.origin)
        guard try TaskBasis.fingerprint(approved.fields) == TaskBasis.fingerprint(mail.fields) else {
            throw ComponentAdapterError.conflict
        }
        // Attachment and origin verification may have taken several requests.
        // Refresh the mutable flags and filing immediately before reservation.
        let latest = try await client.get(.email, ids:[id], properties:Self.revision)
        guard let current = latest["list"]?.list.first, try .string(refs.version(current)) == input["version"],
              try await identityRows(pin.id).first?["identity"] == input["identity"] else {
            throw ComponentAdapterError.conflict
        }
        var receipt = try MailSubmission(operation:request.id,scope:scope,key:key,email:id,
            identity:pin.id,baseline:baseline,blob:draft.field("blobId"),sent:sent,drafts:drafts)
        receipt = try await receipt.reserve(request)
        do {
            let accepted = try await client.submit(emailID:id,identityID:pin.id,state:baseline,
                                                   draftMailbox:drafts,sentMailbox:sent)
            receipt.submission = accepted.id
            receipt.status = "accepted"
            _ = try await receipt.record(request)
        } catch JMAPError.rejected {
            receipt.status = "rejected"
            return try await receipt.record(request)
        } catch {
            // Includes stateMismatch and 429, never silently retry.
            if !session.possibleMutation {
                receipt.status = "rejected"
                _ = try await receipt.record(request)
            }
            throw error
        }
        do { return try await verify(receipt) }
        catch {
            try await session.check()
            return receipt.result
        }
    }

    func reconcile() async throws -> CJ {
        let scope = try MailStorage.scope(session)
        let records = await session.request.store.snapshot().components.mail?.submissions ?? [:]
        let record: MailSubmission?
        if let value = input["operation"], value != .string("") {
            guard let id = value.uuid, let item = records[id], item.scope == scope else { throw ComponentAdapterError.denied }
            record = item
        } else {
            record = records.values.filter { $0.scope == scope }.max { $0.sequence < $1.sequence }
        }
        guard let record else { return .object(["status":.string("empty")]) }
        if ["verified","rejected"].contains(record.status) { return record.result }
        do { return try await verify(record) }
        catch {
            try await session.check()
            return await session.request.store.snapshot().components.mail?.submissions[record.operation]?.result ?? record.result
        }
    }

    /// A dropped response may have no submission id. Inspect exactly the
    /// creations since the pre-send state. Never reconstruct by subject or
    /// addresses, never treat folder membership alone as a successful send.
    func verify(_ existing: MailSubmission) async throws -> CJ {
        var receipt = existing
        let ids: [String]
        if let id = existing.submission { ids = [id] }
        else {
            let pages = try await client.changePages(.emailSubmission,since:existing.baseline)
            ids = pages.flatMap { $0["created"]?.strings ?? [] }
        }
        guard !ids.isEmpty, ids.count <= 100 else { return receipt.result }
        let page = try await client.get(.emailSubmission,ids:ids,properties:["id","emailId","identityId","undoStatus","sendAt"])
        let matches = page["list"]?.list.filter {
            $0["identityId"] == .string(existing.identity) && $0["emailId"] == .string(existing.email)
        } ?? []
        guard matches.count == 1, let row = matches.first else { return receipt.result }
        receipt.submission = try row.field("id")
        let status = try row.field("undoStatus")
        if status == "canceled" {
            receipt.status = "rejected"
            return try await receipt.record(session.request)
        }
        guard ["pending","final"].contains(status) else { return existing.result }
        receipt.status = "accepted"
        _ = try await receipt.record(session.request)
        let item = try await client.get(.email,ids:[receipt.email],properties:["id","blobId","mailboxIds","keywords"])
        let sent = try await role("sent",in:mailboxes())
        receipt.filed = false
        if sent == receipt.sent, let copy = item["list"]?.list.first, copy["blobId"] == .string(receipt.blob),
           copy["mailboxIds"]?[sent] == .bool(true), copy["mailboxIds"]?[receipt.drafts] == nil,
           let flags = copy["keywords"]?.objectValue, flags["$draft"] == nil {
            receipt.filed = true
            // A scheduled submission can be non-cancellable and already in
            // Sent while its release is still in the future (RFC 8621 §7).
            if status == "final", let raw = row["sendAt"]?.stringValue, raw.hasSuffix("Z"),
               let date = ISO8601DateFormatter().date(from:raw), date <= Date.now {
                receipt.status = "verified"
            }
        }
        return try await receipt.record(session.request)
    }
}
