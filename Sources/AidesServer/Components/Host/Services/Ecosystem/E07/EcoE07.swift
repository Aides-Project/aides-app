import AidesCore
import Foundation

enum EcoE07: ServiceAdapter {
    private static func route(_ operation: String, _ fields: Set<String>, _ permission: String? = nil,
                              _ action: String = "read") -> ServiceRoute {
        ServiceRoute(profile:"immich",operation:operation,action:action,origin:"https://immich.invalid",
                     endpoint:.bound,methods:["token"],scopes:Set(["albums.read"] + (permission.map { [$0] } ?? [])),
                     callers:operation == "metadata" ? ["agent"] : ["view"],inputs:fields.union(["resource"]),
                     uses:operation == "metadata" ? [.display,.localModel] :
                        operation == "download" ? [.display,.storage] : [.display])
    }

    static let routes = [
        route("browse",["from","to","tag","page"]),
        route("metadata",["from","to","page"],"metadata.model"),
        route("preview",["id","version"],"assets.view"),
        route("create",["name"],"albums.create","create"),
        route("add",["id","version"],"albums.add","update"),
        route("remove",["id","version"],"albums.remove","update"),
        route("download",["id","version","name","directory"],"assets.download","create"),
        route("upload",["handle","name","digest"],"assets.upload","create")
    ]

    static func requirePurpose(_ grant: DataPurposeGrant?, route: ServiceRoute) throws {
        guard let grant, grant.expiresAt > .now, !grant.sources.isEmpty,
              route.uses.isSubset(of:grant.allowed),
              route.operation != "download" || route.uses == [.display,.storage]
        else { throw ComponentAdapterError.denied }
    }

    static func client(_ session: ServiceSession) throws -> ImmichAPI {
        let r = session.request, account = try session.principal()
        guard let route = routes.first(where:{ $0.operation == session.route.operation }),
              r.operation["id"] == .string(route.operation), route.action == r.action,
              route.callers.contains(r.caller), route.scopes.isSubset(of:account.scopes),
              r.binding.entry == "immich", r.profile == "immich", account.entry == r.binding.entry,
              r.operation["connection"] == .string("immich"), let generation = r.binding.generation,
              let lease = r.accountLease, let resource = r.selector,
              r.settings["resources"] == .array([.string(resource)]),
              r.input["resource"] == .string(resource) || r.input["resource"] == nil &&
                ["browse","metadata"].contains(route.operation),
              r.caller == "agent" ? r.localModel == true : r.mailBasis == nil,
              try session.endpoint().url() == ServiceEndpoint.selfHosted(account).url()
        else { throw ComponentAdapterError.denied }
        try requirePurpose(r.purposeGrant,route:route)
        let authority = try TaskBasis.fingerprint([account.id.uuidString,account.subject,account.generation.uuidString,
            account.workspace.uuidString,account.installation.uuidString,r.binding.area.uuidString,
            r.binding.id.uuidString,generation.uuidString,String(r.binding.version),lease.uuidString,
            r.device.uuidString,r.target?.uuidString ?? "",account.endpoint ?? "",resource])
        return try ImmichAPI(resource:resource,authority:authority) { command,path,query,limit in
            try await session.send(command,path:path,query:query,limit:limit)
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let api = try client(session), input = session.request.input
        let major = try await api.identify()
        let files = ImmichTransfer(session:session,api:api)
        switch session.route.operation {
        case "browse","metadata": return try await api.browse(input,major:major,agent:session.request.caller == "agent")
        case "preview": return try await files.preview(major:major)
        case "create": return try await api.create(input,major:major)
        case "add","remove": return try await api.membership(input,major:major,adding:session.route.operation == "add")
        case "upload": return try await files.upload(major:major)
        case "download": return try await files.download(major:major)
        default: throw ComponentAdapterError.denied
        }
    }

    /// Inspect local grants and the sealed selection without speculative HTTP.
    /// Every write checks current provider identity and scope after approval.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        guard route.action != "read" else { return nil }
        let session = try await route.authorize(request,transport:.init())
        let api = try client(session)
        let files = ImmichTransfer(session:session,api:api)
        let input = request.input
        let heading = try "Immich · " + session.principal().name.debugDescription + " · " +
            session.endpoint().url().absoluteString + "\n" + api.resource + "\n"
        if route.operation == "create" {
            return try heading + "New private album / 新建私有相册 · " + ImmichAPI.newName(input).debugDescription
        }
        if route.operation == "upload" {
            let file = try await files.source()
            return try heading + file.name.debugDescription + " (\(file.size) B) · SHA-256 " + input.field("digest") +
                "\n→ photo.jpg · New library copy without metadata / 向图库上传去除元数据的副本"
        }
        let item = try api.resolve(input)
        let photo = try heading + item.source.name.debugDescription + " · " + item.asset.created +
            " · " + input.field("id") + "\n"
        if route.operation == "download" {
            let folder = try await files.destination()
            return try photo + "→ " + folder.root.lastPathComponent.debugDescription + "/" +
                ImmichAPI.newName(input).debugDescription + " · New JPEG copy / 另存 JPEG 副本"
        }
        guard item.source.writable, item.asset.owner == api.user else { throw ComponentAdapterError.denied }
        let warning = "\nNo atomic version check / 服务器不支持原子版本检查"
        if route.operation == "add", let target = item.destination, target.writable {
            return photo + "Add to / 加入 → " + target.name.debugDescription + warning
        }
        guard route.operation == "remove" else { throw ComponentAdapterError.denied }
        return photo + "Remove membership only / 仅移出相册，保留原件" + warning
    }
}

extension EcoE07 {
    static func localGrant(_ selector: String, action: String, account: HostAccount) throws {
        _ = try ImmichAPI.identifiers(selector)
        guard account.entry == "immich", account.declaration == "immich", account.method == "token",
              account.origin == "https://immich.invalid", !account.expired,
              account.scopes.contains("albums.read"), ["list","read"].contains(action),
              account.scopes.contains("assets.upload") || action == "list" && account.scopes.contains("assets.download"),
              try ServiceEndpoint.selfHosted(account).scheme == "https"
        else { throw ComponentAdapterError.denied }
    }
}
