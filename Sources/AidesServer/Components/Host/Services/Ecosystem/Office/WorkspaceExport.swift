import AidesCore
import Foundation

extension WorkspaceOffice {
    static func requireExport(_ session: ServiceSession) throws {
        let request = session.request
        guard request.action == "create", request.conditional == nil,
              session.route.operation == "export", session.route.inputs == ["directory"],
              session.route.uses == [.display,.storage], request.settings["operations"]?.strings.contains("list") == true,
              let grant = request.purposeGrant, grant.expiresAt > .now,
              grant.allowed.isSuperset(of:[.display,.storage]),
              let directory = request.input["directory"]?.stringValue, directory.utf8.count == 64,
              request.input == .object(["directory":.string(directory)])
        else { throw ComponentAdapterError.denied }
    }

    /// The approval is local. Do not download or even open the remote file on review.
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.operation["id"] == .string("export") else { return nil }
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter {
            $0.profile == request.profile && $0.operation == "export"
        }
        guard let id = request.selector, routes.count == 1, let route = routes.first
        else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        let office = try Self(session,id:id)
        let account = try session.principal(), output = try await office.destination(session)
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        var lines = ["Google " + office.title + " · " + account.name.debugDescription + " · " + id,
                     chinese ? "将当前完整文件导出为新副本，不覆盖原件。" :
                        "Export the entire current file as a new copy. The original stays unchanged."]
        if office.product == .slides {
            lines.append(chinese ? "副本可能包含演讲者备注。" : "This copy may include speaker notes.")
        }
        lines.append("→ " + output.path.debugDescription)
        return lines.joined(separator:"\n")
    }

    private func file(_ session: ServiceSession, input: CJ = .object([:])) throws -> HostRequest {
        try Self.requireExport(session)
        let r = session.request
        return HostRequest(input:input,operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:"view",profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:r.selector,
            localModel:nil,conditional:nil,check:{
                try await session.check()
                try Self.requireExport(session)
            },credential:{ throw ComponentAdapterError.denied })
    }

    func destination(_ session: ServiceSession) async throws -> URL {
        let r = try file(session)
        let directory = try session.request.input.field("directory")
        let name = "Google-" + title + "-" + r.id.uuidString + "." + format
        let scope = try await HostFiles.scope(r)
        let target = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard case .external(let pin) = target.source, pin.name == nil,
              let grant = try HostFileSelection.grants(r.settings)["output"],
              grant.resource == r.selector, grant.pin == pin, grant.actions == ["create"],
              grant.binding == r.binding.id, grant.target == r.target, grant.entry == product.rawValue
        else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(r,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin.root.appending(path:name)
    }

    func validate(_ response: ServiceResponse) throws {
        try response.requireSuccess()
        guard response.status == 200, (1...Self.limit).contains(response.body.count),
              response.headers["content-type"]?.split(separator:";").first?.lowercased() == mime
        else { throw ComponentAdapterError.invalid }
        do {
            let entries = try OfficeArchive(response.body,decodedLimit:64 << 20).members
            guard let types = entries["[Content_Types].xml"], !types.isEmpty,
                  entries["_rels/.rels"]?.isEmpty == false, entries[mainPart]?.isEmpty == false,
                  String(data:types,encoding:.utf8)?.contains("/" + mainPart) == true
            else { throw ComponentAdapterError.invalid }
        } catch is CancellationError { throw CancellationError() }
        catch AppleFailure.tooLarge { throw ComponentAdapterError.limit }
        catch { throw ComponentAdapterError.invalid }
    }

    func save(_ bytes: Data, session: ServiceSession) async throws -> CJ {
        try await Self.approved(session.request)
        let name = try await destination(session).lastPathComponent
        let scope = try await HostFiles.scope(file(session))
        let token = try await HostFileVault.shared.issue(HostFile.stage(bytes,name:name),scope:scope)
        do {
            let args = try CJ.object(["directory":.string(session.request.input.field("directory")),
                                      "name":.string(name),"handle":.string(token)])
            let result = try await FileSaveHost.execute(file(session,input:args))
            await HostFileVault.shared.revoke(token)
            return result
        } catch {
            await HostFileVault.shared.revoke(token)
            throw error
        }
    }
}
