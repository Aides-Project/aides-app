import AidesCore
import Foundation

struct MailFilePin: Codable, Sendable {
    let file: MailAttachment
    let original: IMAPAttachment?
}

private actor MailFileBuffer {
    var data = Data()
    func add(_ block:Data) { data.append(block) }
}

extension MailWriter {
    func attach() async throws -> CJ {
        let request = session.request
        let scope = try await HostFiles.scope(request)
        let handle = try input.field("handle")
        let file = try await HostFileVault.shared.resolve(handle,scope:scope,action:"read")
        let name = try ContentPartBudget.attachmentName(file.name)
        let data = try await HostFiles.read(request,handle:handle,limit:8 << 20)
        let digest = ComponentAdapterHost.digest(data)
        guard name.utf8.count <= 255, input["name"] == .string(name), input["digest"] == .string(digest) else {
            throw ComponentAdapterError.conflict
        }
        let pin = MailAttachment(blob:handle,name:name,size:data.count,digest:digest)
        let token = try refs.seal("compose-file",MailFilePin(file:pin,original:nil))
        return .object(["status":.string("verified"),"attachment":.string(token),
                        "name":.string(name),"digest":.string(digest)])
    }

    func pins(_ mail:MailCompose) throws -> [MailFilePin] {
        guard mail.attachments.isEmpty || session.route.scopes.contains("mail.attachment") else {
            throw ComponentAdapterError.denied
        }
        let values:[MailFilePin] = try mail.attachments.map { try refs.read("compose-file",$0) }
        guard values.reduce(0,{ $0 + $1.file.size }) <= 8 << 20 else { throw ComponentAdapterError.limit }
        return values
    }

    private func local(_ file:MailAttachment) async throws -> Data {
        let request = session.request, binding = request.binding
        try await session.check()
        let state = await request.store.snapshot()
        guard ["draft","send"].contains(session.route.operation), request.caller == "view",
              request.settings["resources"]?.strings.contains("attachments") == true,
              let target = request.target, state.devices?.host == target, let generation = binding.generation,
              let package = state.installed?[binding.component], let build = package.generation else {
            throw ComponentAdapterError.denied
        }
        let selection = try HostFileScope(workspace:session.principal().workspace,installation:binding.component,
            package:build.uuidString + "/" + package.manifest.version + "/" + (package.digest ?? ""),
            area:binding.area,epoch:state.components.areaEpochs?[binding.area],binding:binding.id,
            generation:generation,version:binding.version,device:request.device,target:target,
            resource:"attachments",caller:request.caller)
        let buffer = MailFileBuffer()
        let digest = try await HostFileVault.shared.stream(file.blob,scope:selection,limit:8 << 20,check:{ selected in
            try await HostFiles.check(request,file:selected)
            guard selected.name == file.name, selected.size == file.size else { throw ComponentAdapterError.conflict }
        },consume:{ await buffer.add($0) })
        guard digest == file.digest else { throw ComponentAdapterError.conflict }
        return await buffer.data
    }

    func files(_ mail:MailCompose) async throws -> [SMTPAttachment] {
        var result = [SMTPAttachment]()
        for (pin,token) in try zip(pins(mail),mail.attachments) {
            let bytes:Data
            if let original = pin.original {
                guard !smtp, original.item == pin.file else { throw ComponentAdapterError.denied }
                let reader = try IMAPReader(session)
                let source = try await reader.client.message(original.message)
                guard source.draft, source.version == original.version,
                      let current = try await reader.incoming(original.message,version:original.version)
                        .first(where:{ $0.0.item == pin.file }) else { throw ComponentAdapterError.conflict }
                bytes = current.1
            } else { bytes = try await local(pin.file) }
            result.append(SMTPAttachment(token:token,pin:pin.file,data:bytes))
        }
        return result
    }
}
