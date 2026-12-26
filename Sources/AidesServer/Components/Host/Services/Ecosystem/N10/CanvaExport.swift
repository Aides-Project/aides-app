import AidesCore
import CoreGraphics
import Foundation
import ImageIO

extension EcoN10 {
    /// Scope and destination are resolved locally. Reviewing a billable action
    /// never generates a design, opens an editing session or issues a download.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) }),
              let selector = request.selector else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let session = try await route.authorize(request,transport:.init())
        let account = try session.principal()
        _ = try CanvaScope(selector,subject:account.subject)
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        var review = ["Canva MCP · " + account.name.debugDescription + " · " + selector.debugDescription, route.operation]
        if route.operation == "generate" {
            review.append(chinese ? "文字将发给 Canva，生成可能扣除额度。无附件。" :
                "The brief goes to Canva. Generation may use credits. No attachments.")
        }
        for key in ["id","page","version","job","candidate","brief","before","after","format"] {
            if let field = request.input[key] {
                if let value = field.stringValue { review.append(key + " · " + value.debugDescription) }
                else if let number = field.intValue { review.append(key + " · " + String(number)) }
            }
        }
        if route.operation == "export" {
            let destination = try await CanvaExport.destination(session)
            review.append("→ " + destination.path.debugDescription)
        }
        return review.joined(separator:"\n")
    }
}

enum CanvaExport {
    static let required: Set<DataPurpose> = [.display, .storage]

    /// A folder handle authorizes a destination only. Match the actual source,
    /// grant generation and both purposes before any persistent use.
    static func requirePermission(_ pinned: DataPurposeGrant?, live: DataPurposeGrant?) throws {
        guard let pinned, let live, pinned.sources == live.sources,
              required.isSubset(of:live.allowed), live.expiresAt > .now,
              required.allSatisfy({ pinned.permits($0,current:live.sources) })
        else { throw ComponentAdapterError.denied }
    }

    private static func check(_ session: ServiceSession) async throws {
        try await session.check()
        let r = session.request
        guard let resource = r.selector, try !session.principal().expired else { throw ComponentAdapterError.denied }
        let state = await r.store.snapshot()
        let current = try DataPurposePolicy.grant(for:r.operation,binding:r.binding,state:state,resource:resource)
        try requirePermission(r.purposeGrant,live:current)
    }

    static func file(_ session: ServiceSession, args: CJ = .object([:])) throws -> HostRequest {
        let r = session.request
        guard r.profile == "canva", r.caller == "view", r.action == "create", session.route.operation == "export",
              r.localModel == nil, r.mailBasis == nil, r.conditional == nil else { throw ComponentAdapterError.denied }
        return HostRequest(input:args,operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:r.caller,profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:r.selector,
            localModel:nil,conditional:nil,check:{ try await check(session) },
            credential:{ throw ComponentAdapterError.denied },purposeGrant:r.purposeGrant)
    }

    static func destination(_ session: ServiceSession) async throws -> URL {
        let r = try file(session), input = session.request.input
        let id = try CanvaAPI.designID(input["id"]), directory = try input.field("directory")
        guard let page = input["page"]?.intValue,(1...1000).contains(page),let format = input["format"]?.stringValue,
              ["png","pdf"].contains(format) else { throw ComponentAdapterError.invalid }
        let name = "Canva-" + id + "-p" + String(page) + "." + format
        let scope = try await HostFiles.scope(r)
        let target = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard case .external(let pin) = target.source, pin.name == nil,
              let grant = try HostFileSelection.grants(r.settings)["output"],
              grant.pin == pin, grant.resource == r.selector, grant.actions == ["create"]
        else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(r,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin.root.appending(path:name)
    }

    static func validate(_ response: ServiceResponse, format: String) throws {
        if [401,403,410].contains(response.status) { throw ComponentAdapterError.unavailable }
        guard response.status == 200, (1...(32 << 20)).contains(response.body.count),
              let mime = response.headers["content-type"]?.split(separator:";").first?.lowercased()
        else { throw ComponentAdapterError.invalid }
        if format == "pdf", mime == "application/pdf", response.body.starts(with:Data("%PDF-".utf8)),
           let source = CGDataProvider(data:response.body as CFData), let pdf = CGPDFDocument(source),
           !pdf.isEncrypted, pdf.numberOfPages == 1, pdf.page(at:1) != nil { return }
        if format == "png", mime == "image/png", response.body.starts(with:[137,80,78,71,13,10,26,10]),
           let image = CGImageSourceCreateWithData(response.body as CFData,nil), CGImageSourceGetCount(image) == 1,
           let info = CGImageSourceCopyPropertiesAtIndex(image,0,nil) as? [CFString:Any],
           let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
           (1...16000).contains(width), (1...16000).contains(height), width * height <= 64_000_000,
           CGImageSourceGetStatus(image) == .statusComplete,
           CGImageSourceCreateThumbnailAtIndex(image,0,[kCGImageSourceThumbnailMaxPixelSize:128,
                kCGImageSourceCreateThumbnailFromImageAlways:true] as CFDictionary) != nil { return }
        throw ComponentAdapterError.invalid
    }

    static func download(_ session: ServiceSession, ticket: String, format: String) async throws -> CJ {
        try await check(session)
        let response = try await session.transport.ticket(ticket,hosts:["export-download.canva.com"],
                                                         limit:32 << 20,beforeWrite:{ try await check(session) })
        try await check(session)
        try validate(response,format:format)
        let name = try await destination(session).lastPathComponent
        let scope = try await HostFiles.scope(file(session))
        let handle = try await HostFileVault.shared.issue(HostFile.stage(response.body,name:name),scope:scope)
        do {
            let args = try CJ.object(["directory":.string(session.request.input.field("directory")),
                                      "name":.string(name),"handle":.string(handle)])
            try await check(session)
            let result = try await FileSaveHost.execute(file(session,args:args))
            await HostFileVault.shared.revoke(handle)
            return result
        } catch {
            await HostFileVault.shared.revoke(handle)
            throw error
        }
    }
}
