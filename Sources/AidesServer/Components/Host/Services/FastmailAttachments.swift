import AidesCore
import Foundation

/// Email/get selects the blobs. No URL, account ID or blob ID is accepted
/// from the page. JMAPClient.download never follows a cross-origin template.
struct FastmailPart: Codable, Equatable {
    let blob: String
    let name: String
    let size: Int

    static func parts(_ row: CJ) throws -> [Self] {
        guard let files = row["attachments"]?.arrayValue else { throw ComponentAdapterError.invalid }
        guard files.count <= 5 else { throw ComponentAdapterError.limit }
        var total = 0
        return try files.map { file in
            let blob = try file.field("blobId")
            let name = try ContentPartBudget.attachmentName(file.field("name"))
            guard JMAPSession.validID(blob), name.utf8.count <= 255,
                  file["subParts"] == nil || file["subParts"] == .null || file["subParts"] == .array([]),
                  let size = file["size"]?.intValue else { throw ComponentAdapterError.invalid }
            guard (0...((8 << 20) - total)).contains(size) else { throw ComponentAdapterError.limit }
            total += size
            return Self(blob:blob, name:name, size:size)
        }
    }

    func bytes(_ client: JMAPClient) async throws -> Data {
        let data = try await client.download(blobID:blob, limit:max(1,size))
        guard data.count == size else { throw ComponentAdapterError.conflict }
        return data
    }
}

extension FastmailReader {
    func incomingParts() async throws -> [FastmailPart] {
        guard session.request.caller == "view", client.scopes.contains("mail.attachment") else {
            throw ComponentAdapterError.denied
        }
        let (row, _) = try await selected(Self.revision + ["attachments"])
        return try FastmailPart.parts(row)
    }

    private struct Selection: Codable {
        let message: String
        let revision: String
        let file: FastmailPart
        let digest: String
    }

    func attachmentRows() async throws -> CJ {
        let files = try await incomingParts()
        let refs = try MailPins(session)
        var items = [CJ]()
        for file in files {
            let digest = try await ComponentAdapterHost.digest(file.bytes(client))
            let pin = try Selection(message:input.field("id"), revision:input.field("version"), file:file, digest:digest)
            items.append(try .object(["attachment":.string(refs.seal("incoming",pin)),
                                      "name":.string(file.name),"size":.int(file.size),"digest":.string(digest)]))
        }
        if !files.isEmpty, try await incomingParts() != files { throw ComponentAdapterError.conflict }
        return .object(["status":.string(items.isEmpty ? "empty" : "ok"),"items":.array(items)])
    }

    func attachmentBytes() async throws -> (name:String, data:Data) {
        let pin: Selection = try MailPins(session).read("incoming",input.field("attachment"))
        guard input["id"] == .string(pin.message), input["version"] == .string(pin.revision),
              try await incomingParts().contains(pin.file) else { throw ComponentAdapterError.conflict }
        let data = try await pin.file.bytes(client)
        guard ComponentAdapterHost.digest(data) == pin.digest, try await incomingParts().contains(pin.file)
        else { throw ComponentAdapterError.conflict }
        return (pin.file.name,data)
    }
}
