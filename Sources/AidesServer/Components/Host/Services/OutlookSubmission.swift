import AidesCore
import Foundation

extension OutlookMail {
    func submit() async throws -> CJ {
        let mail = try MailCompose(input,sending:true)
        let identity: MailIdentity = try resolve("identity",input.field("identity"))
        guard identity.address == mail.fields["from"], try await self.identity().digest == identity.digest else {
            throw ComponentAdapterError.conflict
        }
        let sent = try await folder("sentitems")
        let draft = try await readDraft()
        let digest = try self.digest(mail)
        guard try self.digest(draft.letter) == digest else { throw ComponentAdapterError.conflict }
        let request = session.request
        var receipt = try MailSubmission(operation:request.id,scope:scope,key:draft.key,email:Self.remote(draft.row),
            identity:identity.id,baseline:draft.record.digest,blob:digest,sent:sent,drafts:Self.remote(draft.row,"parentFolderId"))
        // Graph does not document an atomic compare-and-send. Recheck the
        // exact draft after source/attachment reads, then persist before POST.
        _ = try await selected()
        receipt = try await receipt.reserve(request)
        let response = try await session.submitOutlookDraft(receipt.email)
        switch response.status {
        case 202:
            receipt.status = "accepted"
            _ = try await receipt.record(request)
            return try await verifySent(receipt)
        case 400,401,403,404,409,412,422,429:
            receipt.status = "rejected"
            return try await receipt.record(request)
        default: throw ComponentAdapterError.unknown
        }
    }

    func reconcile() async throws -> CJ {
        let all = await session.request.store.snapshot().components.mail?.submissions ?? [:]
        let receipt: MailSubmission?
        if let value = input["operation"], value != .string("") {
            guard let id = value.uuid, let found = all[id], found.scope == scope else { throw ComponentAdapterError.denied }
            receipt = found
        } else {
            receipt = all.values.filter { $0.scope == scope }.max { $0.sequence < $1.sequence }
        }
        guard let receipt else { return .object(["status":.string("empty")]) }
        return try await verifySent(receipt)
    }

    private func verifySent(_ receipt: MailSubmission) async throws -> CJ {
        guard ["accepted","unknown"].contains(receipt.status) else { return receipt.result }
        let request = session.request
        guard let record = await request.store.snapshot().components.mail?.remote[receipt.key],
              record.scope == scope, record.digest == receipt.baseline else { throw ComponentAdapterError.denied }
        do {
            let meta = try await message(receipt.email)
            guard meta["isDraft"] == .bool(false), meta["parentFolderId"] == .string(receipt.sent)
            else { return receipt.result }
            let sent = try await message(receipt.email,fields:Self.draftFields + ",sentDateTime,internetMessageId",
                                         pinned:.string(version(meta)),textBody:true)
            guard let timestamp = sent["sentDateTime"]?.stringValue, let date = ISO8601DateFormatter().date(from:timestamp),
                  date.timeIntervalSince1970 > 0, date <= Date.now.addingTimeInterval(300),
                  sent["internetMessageId"]?.stringValue?.isEmpty == false,
                  try await digest(unpack(sent,original:record.origin)) == receipt.blob else { return receipt.result }
            var proven = receipt
            proven.status = "verified"
            proven.filed = true
            return try await proven.record(request)
        } catch {
            try await session.check()
            return receipt.result
        }
    }
}
