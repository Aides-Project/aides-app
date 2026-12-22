import AidesCore
import Foundation

private actor OutlookBuffer {
    var bytes = Data()
    func append(_ block: Data) { bytes.append(block) }
}

struct OutlookAttachment: Codable, Sendable {
    let file: MailAttachment
    let message: String?
    let revision: String?
}

extension OutlookMail {
    static let maxFiles = 2 << 20

    func attach() async throws -> CJ {
        let request = session.request
        let selected = try await HostFiles.scope(request)
        let handle = try input.field("handle")
        let file = try await HostFileVault.shared.resolve(handle,scope:selected,action:"read")
        let name = try ContentPartBudget.attachmentName(file.name)
        let bytes = try await HostFiles.read(request,handle:handle,limit:Self.maxFiles)
        let digest = ComponentAdapterHost.digest(bytes)
        guard name.utf8.count <= 255, input["name"] == .string(name), input["digest"] == .string(digest)
        else { throw ComponentAdapterError.conflict }
        let pin = MailAttachment(blob:handle,name:name,size:bytes.count,digest:digest)
        let reference = try issue("attachment",OutlookAttachment(file:pin,message:nil,revision:nil))
        return .object(["status":.string("verified"),"name":.string(name),"digest":.string(digest),
                        "attachment":.string(reference)])
    }

    /// Graph inline file attachments are uploaded only with the approved
    /// draft. Resolve the very same H1 handle, build, grant and bytes again.
    private func localBytes(_ pin: MailAttachment) async throws -> Data {
        let request = session.request, binding = request.binding
        try await request.check()
        let state = await request.store.snapshot()
        guard session.route.operation == "draft", request.caller == "view",
              request.settings["resources"]?.strings.contains("attachments") == true,
              let target = request.target, state.devices?.host == target, let generation = binding.generation,
              let package = state.installed?[binding.component], let build = package.generation
        else { throw ComponentAdapterError.denied }
        let selection = HostFileScope(workspace:account.workspace,installation:binding.component,
            package:build.uuidString + "/" + package.manifest.version + "/" + (package.digest ?? ""),
            area:binding.area,epoch:state.components.areaEpochs?[binding.area],binding:binding.id,
            generation:generation,version:binding.version,device:request.device,target:target,
            resource:"attachments",caller:request.caller)
        let buffer = OutlookBuffer()
        let digest = try await HostFileVault.shared.stream(pin.blob,scope:selection,limit:Self.maxFiles,check:{ file in
            try await HostFiles.check(request,file:file)
            guard file.name == pin.name, file.size == pin.size else { throw ComponentAdapterError.conflict }
        },consume:{ await buffer.append($0) })
        guard digest == pin.digest else { throw ComponentAdapterError.conflict }
        return await buffer.bytes
    }

    func remoteFiles(_ row: CJ) async throws -> [(OutlookAttachment,Data)] {
        guard session.route.scopes.contains("mail.attachment") else { throw ComponentAdapterError.denied }
        let id = try Self.remote(row), revision = try version(row)
        let response = try await session.send(.get,path:["me","messages",id,"attachments"],
            query:[.init(name:"$top",value:"6")],headers:Self.prefer,limit:3 << 20)
        let page = try OutlookOAuth.json(response)
        guard page["@odata.nextLink"] == nil else { throw ComponentAdapterError.limit }
        var total = 0
        let result = try Self.rows(page,max:5).map { item -> (OutlookAttachment,Data) in
            guard item["@odata.type"] == .string("#microsoft.graph.fileAttachment"),
                  item["isInline"] == .bool(false), let encoded = item["contentBytes"]?.stringValue,
                  let bytes = Data(base64Encoded:encoded), bytes.count <= Self.maxFiles - total else {
                throw ComponentAdapterError.denied
            }
            total += bytes.count
            let name = try ContentPartBudget.attachmentName(item.field("name"))
            guard name.utf8.count <= 255 else { throw ComponentAdapterError.limit }
            let pin = try MailAttachment(blob:Self.remote(item),name:name,size:bytes.count,
                                         digest:ComponentAdapterHost.digest(bytes))
            return (OutlookAttachment(file:pin,message:id,revision:revision),bytes)
        }
        _ = try await message(id,pinned:.string(revision))
        return result
    }

    func upload(_ mail: MailCompose) async throws -> [CJ] {
        var parts = [CJ](), total = 0
        for token in mail.attachments {
            guard session.route.scopes.contains("mail.attachment") else { throw ComponentAdapterError.denied }
            let pin: OutlookAttachment = try resolve("attachment",token)
            let bytes: Data
            if let id = pin.message, let revision = pin.revision {
                let source = try await message(id,pinned:.string(revision))
                guard source["isDraft"] == .bool(true),
                      let copy = try await remoteFiles(source).first(where:{ $0.0.file == pin.file })
                else { throw ComponentAdapterError.conflict }
                bytes = copy.1
            } else { bytes = try await localBytes(pin.file) }
            total += bytes.count
            guard total <= Self.maxFiles else { throw ComponentAdapterError.limit }
            parts.append(.object(["@odata.type":.string("#microsoft.graph.fileAttachment"),
                                  "name":.string(pin.file.name),"contentType":.string("application/octet-stream"),
                                  "contentBytes":.string(bytes.base64EncodedString())]))
        }
        return parts
    }
}

extension OutlookService {
    static func attachmentRows(_ session: ServiceSession) async throws -> CJ {
        let mail = try OutlookMail(session)
        guard session.request.caller == "view", session.route.operation == "attachments",
              session.route.action == "read", session.request.selector == nil else {
            throw ComponentAdapterError.denied
        }
        let files = try await mail.remoteFiles(mail.selected())
        let rows = try files.map { pin, _ -> CJ in
            try .object(["attachment":.string(mail.issue("incoming",pin)), "name":.string(pin.file.name),
                         "size":.int(pin.file.size),"digest":.string(pin.file.digest)])
        }
        return .object(["status":.string(rows.isEmpty ? "empty" : "ok"),"items":.array(rows)])
    }

    static func attachmentBytes(_ session: ServiceSession) async throws -> (name:String, data:Data) {
        let mail = try OutlookMail(session)
        let pin: OutlookAttachment = try mail.resolve("incoming",mail.input.field("attachment"))
        let preview = session.route.operation == "attachmentpreview" && session.route.action == "read"
            && session.request.selector == nil
        let save = session.route.operation == "attachmentsave" && session.route.action == "create"
            && session.route.requiresResource && session.request.selector != nil
        guard session.request.caller == "view", preview || save,
              pin.revision == mail.input["version"]?.stringValue,
              pin.message == (try mail.resolve("message",mail.input.field("id")) as String) else {
            throw ComponentAdapterError.denied
        }
        guard let current = try await mail.remoteFiles(mail.selected()).first(where:{ $0.0.file == pin.file })
        else { throw ComponentAdapterError.conflict }
        return (pin.file.name,current.1)
    }
}
