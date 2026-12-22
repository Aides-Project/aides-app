import AidesCore
import Foundation

extension MailAttachmentService {
    /// Both the remote reader and H1 run under the exact original invocation.
    /// No credential is copied. The file adapter only sees a create operation
    /// constructed here, never caller-supplied paths, names or file handles.
    static func derived(_ session:ServiceSession, input:CJ, ticket:MailAttachmentTicket,
                        file:Bool = false) -> HostRequest {
        let r = session.request
        return HostRequest(input:input,operation:r.operation,execution:r.execution,settings:r.settings,
            action:r.action,capability:file ? "file" : "service",caller:r.caller,profile:file ? nil : r.profile,
            binding:r.binding,device:r.device,id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,
            selector:r.selector,localModel:nil,conditional:nil,check:{
                try await session.check()
                guard try !session.principal().expired else { throw ComponentAdapterError.denied }
                try ticket.check()
            },credential:{ throw ComponentAdapterError.denied })
    }

    static func target(_ session:ServiceSession, ticket:MailAttachmentTicket) async throws -> ComponentFilePin {
        let r = session.request
        guard r.selector == "attachments", r.action == "create", session.route.operation == "attachmentsave",
              let grant = try HostFileSelection.grants(r.settings)["output"], grant.resource == "attachments",
              grant.actions == ["create"], grant.pin.name == nil else { throw ComponentAdapterError.denied }
        let file = derived(session,input:.object([:]),ticket:ticket,file:true)
        let handle = try r.input.field("directory")
        let scope = try await HostFiles.scope(file)
        let selected = try await HostFileVault.shared.resolve(handle,scope:scope,action:"create")
        guard case .external(let pin) = selected.source, pin == grant.pin else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(file,handle:handle,action:"create") { fd,_ in
            try FileSaveDisk.vacant(ticket.name,in:fd)
        }
        return pin
    }

    static func review(_ request:HostRequest) async throws -> String {
        guard let route = (routes + GmailAttachmentService.routes).first(where:{
            $0.profile == request.profile && $0.operation == request.operation["id"]?.stringValue
        }) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        try await validate(session)
        if route.operation == "attachments" { return "List attachments of the selected message" }
        let (ticket,_) = try await MailAttachmentTicket.open(session)
        let description = ticket.name.debugDescription + " (\(ticket.size) B, SHA-256 \(ticket.digest))"
        if route.operation == "attachmentpreview" { return "Preview " + description }
        let pin = try await target(session,ticket:ticket)
        return description + " → " + pin.root.appending(path:ticket.name).path.debugDescription
    }

    static func create(_ session:ServiceSession,ticket:MailAttachmentTicket,data:Data) async throws -> CJ {
        _ = try await target(session,ticket:ticket)
        let r = session.request
        let scope = try await HostFiles.scope(derived(session,input:.object([:]),ticket:ticket,file:true))
        let stage = try HostFile.stage(data,name:ticket.name)
        let token = try await HostFileVault.shared.issue(stage,scope:scope)
        do {
            let fields = try CJ.object(["directory":.string(r.input.field("directory")),
                                        "name":.string(ticket.name),"handle":.string(token)])
            let result = try await FileSaveHost.execute(derived(session,input:fields,ticket:ticket,file:true))
            await HostFileVault.shared.revoke(token)
            return result
        } catch {
            await HostFileVault.shared.revoke(token)
            throw error
        }
    }
}
