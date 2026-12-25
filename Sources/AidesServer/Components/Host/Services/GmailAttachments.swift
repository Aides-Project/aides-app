import AidesCore
import Foundation

private actor GmailBuffer {
    var bytes = Data()
    func append(_ block: Data) { bytes.append(block) }
}

struct GmailAttachment: Codable, Sendable {
    let file: MailAttachment
    let message: String?
    let revision: String?
}

extension GmailMail {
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
        let reference = try issue("attachment",GmailAttachment(file:pin,message:nil,revision:nil))
        return .object(["status":.string("verified"),"name":.string(name),"digest":.string(digest),
                        "attachment":.string(reference)])
    }

    /// Gmail file attachments are uploaded only with the approved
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
        let buffer = GmailBuffer()
        let digest = try await HostFileVault.shared.stream(pin.blob,scope:selection,limit:Self.maxFiles,check:{ file in
            try await HostFiles.check(request,file:file)
            guard file.name == pin.name, file.size == pin.size else { throw ComponentAdapterError.conflict }
        },consume:{ await buffer.append($0) })
        guard digest == pin.digest else { throw ComponentAdapterError.conflict }
        return await buffer.bytes
    }

    func upload(_ mail: MailCompose) async throws -> [(String,Data)] {
        var files = [(String,Data)](), total = 0
        for token in mail.attachments {
            guard session.route.scopes.contains("mail.attachment") else { throw ComponentAdapterError.denied }
            let pin: GmailAttachment = try resolve("attachment",token)
            let bytes: Data
            if let container = pin.message, let digest = pin.revision {
                let old = try await fetch(container)
                guard old.digest == digest, let index = Int(pin.file.blob),
                      old.mime.files.indices.contains(index) else { throw ComponentAdapterError.conflict }
                let (name,data) = old.mime.files[index]
                guard name == pin.file.name, data.count == pin.file.size, ComponentAdapterHost.digest(data) == pin.file.digest
                else { throw ComponentAdapterError.conflict }
                bytes = data
            } else { bytes = try await localBytes(pin.file) }
            total += bytes.count
            guard total <= Self.maxFiles else { throw ComponentAdapterError.limit }
            files.append((pin.file.name,bytes))
        }
        return files
    }

    fileprivate func incomingForView() async throws -> [(GmailAttachment,Data)] {
        do { return try await incoming() }
        catch let issue as GmailRefusal {
            throw issue == .restricted ? ComponentAdapterError.denied : .unavailable
        }
    }

    private func incoming() async throws -> [(GmailAttachment,Data)] {
        guard session.route.scopes.contains("mail.attachment") else { throw ComponentAdapterError.denied }
        let row = try await selected(full:true), id = try Self.remote(row), revision = try version(row)
        var total = 0, result = [(GmailAttachment,Data)]()
        for part in try Self.parts(row) {
            guard let name = part["filename"]?.stringValue, !name.isEmpty else { continue }
            let clean = try ContentPartBudget.attachmentName(name)
            guard let body = part["body"], let size = body["size"]?.intValue, size <= Self.maxFiles - total,
                  clean.utf8.count <= 255, result.count < 5 else { throw ComponentAdapterError.limit }
            let raw: String
            if body["attachmentId"] != nil {
                let attachment = try Self.remote(body,"attachmentId")
                let blob = try await get(["messages",id,"attachments",attachment],limit:3 << 20)
                raw = try blob.field("data")
            } else { raw = try body.field("data") }
            let bytes = try Self.decode(raw,limit:size)
            guard bytes.count == size else { throw ComponentAdapterError.conflict }
            total += size
            let file = MailAttachment(blob:String(result.count),name:clean,size:size,digest:ComponentAdapterHost.digest(bytes))
            result.append((GmailAttachment(file:file,message:id,revision:revision),bytes))
        }
        _ = try await selected()
        return result
    }
}
extension GmailService {
    static func attachmentRows(_ session: ServiceSession) async throws -> CJ {
        let mail = try GmailMail(session)
        guard session.request.caller == "view", session.route.operation == "attachments",
              session.route.action == "read", session.request.selector == nil else {
            throw ComponentAdapterError.denied
        }
        let files = try await mail.incomingForView()
        let rows = try files.map { pin, _ -> CJ in
            try .object(["attachment":.string(mail.issue("incoming",pin)), "name":.string(pin.file.name),
                         "size":.int(pin.file.size),"digest":.string(pin.file.digest)])
        }
        return .object(["status":.string(rows.isEmpty ? "empty" : "ok"),"items":.array(rows)])
    }

    static func attachmentBytes(_ session: ServiceSession) async throws -> (name:String, data:Data) {
        let mail = try GmailMail(session)
        let pin: GmailAttachment = try mail.resolve("incoming",mail.input.field("attachment"))
        let preview = session.route.operation == "attachmentpreview" && session.route.action == "read"
            && session.request.selector == nil
        let save = session.route.operation == "attachmentsave" && session.route.action == "create"
            && session.route.requiresResource && session.request.selector != nil
        guard session.request.caller == "view", preview || save,
              pin.revision == mail.input["version"]?.stringValue,
              pin.message == (try mail.resolve("message",mail.input.field("id")) as String) else {
            throw ComponentAdapterError.denied
        }
        guard let current = try await mail.incomingForView().first(where:{ $0.0.file == pin.file })
        else { throw ComponentAdapterError.conflict }
        return (pin.file.name,current.1)
    }
}
