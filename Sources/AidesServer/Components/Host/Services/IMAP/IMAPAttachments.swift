import AidesCore
import Foundation

struct IMAPAttachment: Codable, Sendable {
    let message: IMAPReference
    let version: String
    let item: MailAttachment
}

extension IMAPReader {
    func incoming(_ ref:IMAPReference,version:String) async throws -> [(IMAPAttachment,Data)] {
        guard session.request.caller == "view", session.route.scopes.contains("mail.attachment") else {
            throw ComponentAdapterError.denied
        }
        let mime = try await MailMIME(client.content(ref,version:version),attachments:true)
        return mime.files.enumerated().map { index,file in
            let item = MailAttachment(blob:String(index),name:file.name,size:file.bytes.count,
                                      digest:ComponentAdapterHost.digest(file.bytes))
            return (IMAPAttachment(message:ref,version:version,item:item),file.bytes)
        }
    }
}

extension IMAPService {
    static func attachmentRows(_ session: ServiceSession) async throws -> CJ {
        guard session.route.operation == "attachments", session.route.action == "read",
              session.request.selector == nil else { throw ComponentAdapterError.denied }
        let reader = try IMAPReader(session)
        let (ref,version) = try reader.selected()
        let items = try await reader.incoming(ref,version:version).map { pin,_ in
            try CJ.object(["attachment":.string(reader.refs.seal("incoming",pin)),
                "name":.string(pin.item.name),"digest":.string(pin.item.digest),"size":.int(pin.item.size)])
        }
        return .object(["status":.string(items.isEmpty ? "empty":"ok"),"items":.array(items)])
    }

    static func attachmentBytes(_ session: ServiceSession) async throws -> (name:String,data:Data) {
        let preview = session.route.operation == "attachmentpreview" && session.route.action == "read"
            && session.request.selector == nil
        let save = session.route.operation == "attachmentsave" && session.route.action == "create"
            && session.route.requiresResource && session.request.selector != nil
        guard preview || save else { throw ComponentAdapterError.denied }
        let reader = try IMAPReader(session)
        let (ref,version) = try reader.selected()
        let pin:IMAPAttachment = try reader.refs.read("incoming",reader.input.field("attachment"))
        guard pin.message == ref, pin.version == version,
              let pair = try await reader.incoming(ref,version:version).first(where:{ $0.0.item == pin.item })
        else { throw ComponentAdapterError.conflict }
        return (pin.item.name,pair.1)
    }
}
