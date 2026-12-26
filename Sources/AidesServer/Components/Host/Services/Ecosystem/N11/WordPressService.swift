import AidesCore
import Foundation

enum EcoN11: ServiceAdapter {
    static let routes: [ServiceRoute] = {
        func route(_ operation: String, _ action: String, _ inputs: Set<String>, _ additional: Set<String> = [],
                   callers: Set<String> = ["view"], uses: Set<DataPurpose> = [.display]) -> ServiceRoute {
            ServiceRoute(profile:"wordpress",operation:operation,action:action,origin:"https://wordpress.invalid",
                         endpoint:.bound,methods:["appPassword"],scopes:additional.union(["posts.read"]),
                         callers:callers,inputs:inputs.union(["resource"]),uses:uses)
        }
        let draft: Set<String> = ["title","body","categories","tags","image"]
        let existing = draft.union(["id","version","zone"])
        let saved = existing.union(["checked"])
        return [
            route("posts","read",["author","status","category","page","search"]),
            route("queue","read",[],callers:["view","widget"]),
            route("terms","read",["kind","page","search"]),
            route("compare","read",existing),
            route("create","create",draft,["posts.write"],callers:["view","agent"],uses:[.display,.localModel]),
            route("edit","update",saved,["posts.write"]),
            route("submit","update",saved,["posts.write"]),
            route("schedule","update",saved.union(["when"]),["posts.publish"]),
            route("publish","update",saved,["posts.publish"]),
            route("upload","create",["handle","name","digest","alt"],["media.upload"])
        ]
    }()

    static func client(_ session: ServiceSession) throws -> WordPressClient {
        let request = session.request
        guard let selector = request.selector, request.settings["resources"] == .array([.string(selector)]),
              request.input["resource"] == nil || request.input["resource"] == .string(selector)
        else { throw ComponentAdapterError.denied }
        _ = try WordPressClient.id(selector)
        let account = try session.principal()
        return WordPressClient(endpoint:try session.endpoint(),username:account.subject,user:selector,
                               discover:{ try await session.wordpressSite() }) { command,path,query in
            try await session.send(command,path:path,query:query)
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let client = try client(session)
        let input = session.request.input
        let site = try await client.identity()
        let operation = session.route.operation
        switch operation {
        case "posts","queue": return try await client.posts(input,site:site,widget:operation == "queue")
        case "terms": return try await client.terms(input)
        case "upload":
            guard site.upload else { throw ComponentAdapterError.denied }
            return try await client.upload(image:source(session),site:site)
        default:
            if session.request.caller == "agent" {
                guard operation == "create", input["image"] == nil, input["categories"] == nil,
                      input["tags"] == nil else { throw ComponentAdapterError.denied }
            }
            return try await client.write(operation,input:input,site:site)
        }
    }

    /// Do not fetch posts, discover a site or send bytes while preparing review.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let session = try await route.authorize(request,transport:.init())
        let client = try client(session)
        let base = try client.endpoint.url().absoluteString
        let header = "WordPress · \(base) · \(client.username.debugDescription) #\(client.user)\n"
        let input = request.input
        if route.operation == "upload" {
            let image = try await source(session)
            return header + "Public media including metadata / 公开媒体及元数据\n" +
                "\(image.name.debugDescription) (\(image.data.count) B) · \(image.alt.debugDescription)\n" +
                "SHA-256 " + ComponentAdapterHost.digest(image.data)
        }
        let draft = try WordPressDraft(input)
        if route.operation == "create" { return header + "New draft / 新建站内草稿\n" + draft.description }
        let zone = try input.field("zone")
        _ = try WordPressClient.Identity.timeZone(zone)
        let post = try WordPressClient.id(input.field("id"))
        let version = try input.field("version")
        guard input["checked"] == .string(version), version.wholeMatch(of:/[a-f0-9]{64}/) != nil
        else { throw ComponentAdapterError.conflict }
        let effect: String
        switch route.operation {
        case "edit": effect = "Replace saved draft / 替换站内草稿"
        case "submit": effect = "Pending review / 送审"
        case "schedule":
            let time = try input.field("when")
            let utc = try WordPressDraft.schedule(time,zone:zone,now:.now)
            effect = "Schedule public post / 定时公开 · \(time) (\(utc)Z)"
        case "publish": effect = "Publish publicly now / 立即公开发布"
        default: throw ComponentAdapterError.denied
        }
        return header + "\(effect) · #\(post) · \(zone)\n\(draft.description)\nSHA-256 \(version)"
    }

    static func source(_ session: ServiceSession) async throws -> WordPressMedia {
        let r = session.request
        guard r.caller == "view", session.route.operation == "upload", r.action == "create",
              let selector = r.selector, r.input["resource"] == .string(selector)
        else { throw ComponentAdapterError.denied }
        let request = HostRequest(input:.object([:]),operation:r.operation,execution:r.execution,settings:r.settings,
            action:"create",capability:"file",caller:r.caller,profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:selector,
            localModel:nil,conditional:nil,check:{ try await session.check() },
            credential:{ throw ComponentAdapterError.denied })
        let handle = try r.input.field("handle")
        let scope = try await HostFiles.scope(request)
        let file = try await HostFileVault.shared.resolve(handle,scope:scope,action:"read")
        guard case .external(let pin) = file.source, pin.name != nil,
              let grant = try HostFileSelection.grants(request.settings)["source"],
              grant.actions.contains("read"), grant.resource == selector, grant.binding == request.binding.id,
              grant.target == request.target, grant.pin.root == pin.root, grant.pin.name == nil || grant.pin == pin,
              try r.input.field("name").utf8.elementsEqual(file.name.utf8) else { throw ComponentAdapterError.denied }
        let limit = 8 << 20
        guard file.size <= limit else { throw ComponentAdapterError.limit }
        try await HostFiles.check(request,file:file)
        let data = try await HostFiles.read(request,handle:handle,limit:limit)
        guard data.count == file.size, r.input["digest"] == .string(ComponentAdapterHost.digest(data))
        else { throw ComponentAdapterError.conflict }
        let mime = file.name.lowercased().hasSuffix(".png") ? "image/png" : "image/jpeg"
        let alt = r.input["alt"]?.text ?? ""
        try WordPressMediaUpload.validate(name:file.name,mime:mime,data:data,alt:alt)
        return WordPressMedia(name:file.name,mime:mime,data:data,alt:alt)
    }
}

struct WordPressMedia: Sendable {
    let name, mime: String
    let data: Data
    let alt: String
}

extension WordPressClient {
    func upload(image: WordPressMedia, site: Identity) async throws -> CJ {
        guard site.upload else { throw ComponentAdapterError.denied }
        let command = ServiceCommand.wordpressUpload(name:image.name,mime:image.mime,data:image.data,alt:image.alt)
        let created = try Self.decode(await send(command,Self.root + ["media"],[]),status:201)
        let id = try Self.id(created["id"])
        let media = try await verifyMedia(id)
        guard media["mime_type"] == .string(image.mime), media["alt_text"] == .string(image.alt)
        else { throw ComponentAdapterError.unknown }
        return .object(["id":.string(id),"site":.string(site.site),"alt":.string(image.alt),
                        "digest":.string(ComponentAdapterHost.digest(image.data))])
    }
}
