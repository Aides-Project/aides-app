import AidesCore
import Foundation

/// One immutable connection and exact resource per invocation. App credentials
/// never enter ComponentAdapterHost, ComponentNetwork or a component script.
private struct GitHubService: Sendable {
    private enum CreateError: Error { case rejected }

    let access: String
    let repository: GitHubAppRepository?
    let transport: ServiceTransport
    let legacy: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))?
    let check: @Sendable () async throws -> Void
    let call: ComponentInvocation

    static func open(_ call:ComponentInvocation, op:CJ, args:CJ, state:ServerState,
                     child:Bool, reviewing:Bool = false) async throws -> Self {
        let denied = ComponentAdapterError.denied
        guard let package = state.installed?[call.binding.component], package.manifest.id == "github" else { throw denied }
        let action = try GitHubOperation(op,package:package)
        guard let scope = action.scope, let host = call.host,
              let id = call.settings["connection"]?.uuid,
              let row = state.components.connections[id], row["origin"] == .string(GitHubOperation.origin),
              let resource = args["resource"]?.stringValue,
              AppleSourceGrant.ordinaryResources(call.settings).contains(resource),
              let schema = op["input"], call.binding.entry == "repository"
        else { throw denied }
        try ComponentSchema.check(args,schema)
        _ = try action.request(args)
        try call.gateway.registry.verifyContents(package)
        let generation = package.generation
        let lease = try state.connectionLease(id)
        let check: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let current = await call.store.snapshot()
            guard try call.resolve(current,name:action.rawValue,child:child) == op,
                  current.installed?[call.binding.component]?.generation == generation,
                  try current.connectionLease(id) == lease, current.components.connections[id] == row
            else { throw denied }
            if action == .post {
                let receipt = current.components.receipts[call.id]
                if reviewing {
                    guard receipt == nil else { throw ComponentAdapterError.conflict }
                } else {
                    guard receipt?["status"] == .string("dispatching"),
                          receipt?["digest"] == .string(try TaskBasis.fingerprint(call.payload)),
                          receipt?["githubComment"] != nil, receipt?["githubStamp"] != nil,
                          receipt?["approver"]?.uuid != nil else { throw denied }
                }
            }
        }
        try await check()
        let vault = HostAccountVault(host:host)
        let coordinator = OAuthCoordinator.current
        if row["generation"] == nil {
            guard action == .post else { throw denied }
            let key = try vault.httpKey(for:id,in:state)
            return Self(access:key,repository:nil,transport:coordinator.transport,legacy:call.delivery.transport,
                        check:{
                            try await check()
                            guard try vault.httpKey(for:id,in:await call.store.snapshot()) == key else { throw denied }
                        },call:call)
        }
        let account = try HostAccount.decode(row)
        let repo = try GitHubAppRepository.selection(call.settings,for:account)
        guard resource == repo.fullName, let appID = GitHubAppOAuth.appID,
              account.scopes.contains(scope), repo.scopes.contains(scope) else { throw denied }
        let secret = try await coordinator.credential(account,host:host,store:call.store,check:check)
        let live: @Sendable () async throws -> Void = {
            try await check()
            guard !secret.expired, try vault.read(account).version == secret.version else { throw denied }
        }
        let api = GitHubAppAPI(access:secret.access,transport:coordinator.transport,check:live)
        do {
            try await api.verify(repo,appID:appID,subject:account.subject,requiring:[scope])
        } catch GitHubAppAPI.Failure.permission { throw GitHubReadFailure.denied }
          catch ComponentAdapterError.limit { throw GitHubReadFailure.limit }
          catch ComponentAdapterError.unavailable { throw GitHubReadFailure.unavailable }
          catch is ServiceTransportError { throw GitHubReadFailure.unavailable }
        return Self(access:secret.access,repository:repo,transport:coordinator.transport,legacy:nil,check:live,call:call)
    }

    private func send(_ path:[String], query:[URLQueryItem] = [], body:CJ? = nil) async throws -> CJ {
        let endpoint = try ServiceEndpoint(official:GitHubOperation.origin)
        let url = try endpoint.url(segments:path,query:query)
        let method = body == nil ? "GET" : "POST"
        guard !access.isEmpty, access.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.denied }
        var headers = ["Accept":"application/vnd.github+json","Authorization":"Bearer " + access]
        let bytes = try body.map { try JSONEncoder.sortedComponent($0) }
        if bytes != nil {
            headers["Content-Type"] = "application/json"
            headers["Idempotency-Key"] = call.id.uuidString
        }
        try await check()
        let reply: ServiceResponse
        if let legacy {
            guard repository == nil else { throw ComponentAdapterError.denied }
            var request = URLRequest(url:url,timeoutInterval:12)
            request.httpMethod = method
            request.httpBody = bytes
            request.allHTTPHeaderFields = headers
            request.setValue("Aides",forHTTPHeaderField:"User-Agent")
            request.setValue("2026-03-10",forHTTPHeaderField:"X-GitHub-Api-Version")
            let (data,response) = try await legacy(request)
            guard response.url == url, data.count <= 1 << 20 else { throw ComponentAdapterError.failed }
            reply = ServiceResponse(status:response.statusCode,
                headers:["content-type":response.value(forHTTPHeaderField:"Content-Type") ?? ""],body:data)
        } else {
            do {
                reply = try await transport.send(endpoint,url:url,method:method,headers:headers,body:bytes,
                                                 limit:1 << 20,timeout:15,beforeWrite:check)
            } catch is ServiceTransportError { throw GitHubReadFailure.unavailable }
        }
        try await check()
        if body == nil {
            switch reply.status {
            case 200: break
            case 401: throw GitHubReadFailure.expired
            case 403 where reply.headers["x-ratelimit-remaining"] == "0" || reply.retryAfter != nil,
                 429: throw GitHubReadFailure.limit
            case 403: throw GitHubReadFailure.denied
            case 404: throw GitHubReadFailure.missing
            case 408, 500...599: throw GitHubReadFailure.unavailable
            default: throw GitHubReadFailure.failed
            }
        } else if [400,401,403,404,410,422,429].contains(reply.status) {
            // GitHub explicitly rejected this create.
            throw CreateError.rejected
        } else if reply.status != 201 { throw ComponentAdapterError.unknown }
        // The strict decoder accepts object roots only. GitHub also returns
        // arrays for pull and comment pages. Retain duplicate-key/depth checks
        // across the whole value without allowing extra top-level fields.
        var document = Data(#"{"result":"#.utf8)
        document.append(reply.body)
        document.append(125)
        guard OAuthStandardService.isJSON(reply), !reply.body.contains(Data(access.utf8)),
              let envelope = try? ComponentJSONDocument.decode(document,path:"github"),
              envelope.objectValue?.count == 1, let result = envelope["result"],
              !result.containsCredential(access) else { throw GitHubReadFailure.failed }
        return result
    }

    func review(_ op:CJ) async throws -> GitHubCommentReview {
        let input = call.input
        let path = try GitHubOperation.repository(input.field("resource"))
        let number = try GitHubOperation.id(input["number"])
        let user = try await send(["user"])
        let pull = try await send(path + ["pulls",String(number)])
        if let repository {
            guard user["id"] == .int(repository.userID),
                  pull["base"]?["repo"]?["id"] == .int(repository.repositoryID),
                  pull["base"]?["repo"]?["owner"]?["id"] == .int(repository.ownerID)
            else { throw ComponentAdapterError.conflict }
        }
        return try GitHubCommentReview(input:input,user:user,pull:pull,
                                      requireHead:op["input"]?["required"]?.strings.contains("sha") == true)
    }

    func read(_ route:GitHubOperation, args:CJ) async throws -> CJ {
        let request = try route.request(args)
        let data = try await send(request.path,query:request.query)
        if route == .page, let repository {
            guard let pulls = data.arrayValue, pulls.allSatisfy({
                $0["base"]?["repo"]?["id"] == .int(repository.repositoryID) &&
                $0["base"]?["repo"]?["owner"]?["id"] == .int(repository.ownerID)
            }) else { throw ComponentAdapterError.denied }
        }
        return .object(["status":.int(200),route == .checks ? "data" : "items":data])
    }

    func post(_ approved:GitHubCommentReview) async throws -> CJ {
        let request = try GitHubOperation.post.request(call.input)
        let number = try GitHubOperation.id(call.input["number"])
        let name = try call.input.field("resource")
        let text = try call.input.field("body")
        let issue = GitHubOperation.origin + "/repos/\(name)/issues/\(number)"
        func matches(_ value:CJ) -> Bool {
            guard let id = try? GitHubOperation.id(value["id"]),
                  value["user"]?["id"] == .int(approved.identity),
                  value["body"]?.stringValue?.utf8.elementsEqual(text.utf8) == true,
                  value["issue_url"]?.stringValue?.lowercased() == issue.lowercased(),
                  let html = value["html_url"]?.stringValue?.lowercased()
            else { return false }
            return ["pull","issues"].contains {
                html == "https://github.com/\(name.lowercased())/\($0)/\(number)#issuecomment-\(id)"
            }
        }
        do {
            let result = try await send(request.path,body:.object(["body":.string(text)]))
            guard matches(result), let id = result["id"], let link = result["html_url"] else { throw ComponentAdapterError.unknown }
            let projected = CJ.object(["id":id,"body":.string(text),"html_url":link])
            return .object(["status":.int(201),"data":projected])
        } catch CreateError.rejected { throw ComponentAdapterError.conflict }
        catch {
            // GitHub does not give issue comments a replay-safe create
            // primitive. Check for an exact match under a separate read grant.
            // It may predate this attempt, so never promote a match to success.
            if let comments = try? await reconcile(), comments.contains(where:matches) {
                try? await call.store.update { state in
                    guard var row = state.components.receipts[call.id]?.objectValue,
                          row["status"] == .string("dispatching"), row["githubComment"] == .string(approved.key) else { return }
                    row["githubMatch"] = .bool(true)
                    state.components.receipts[call.id] = .object(row)
                }
            }
            throw ComponentAdapterError.unknown
        }
    }

    private func reconcile() async throws -> [CJ] {
        try await check()
        let state = await call.store.snapshot()
        guard call.settings["operations"]?.strings.contains("comments") == true,
              let package = state.installed?[call.binding.component],
              let op = package.definition(call.binding)?["operations"]?.list.first(where:{ $0["id"] == .string("comments") }),
              try GitHubOperation(op,package:package) == .comments,
              let id = call.settings["connection"]?.uuid, let row = state.components.connections[id]
        else { throw ComponentAdapterError.denied }
        if let repository {
            let account = try HostAccount.decode(row)
            guard account.scopes.contains("pulls.read"), let appID = GitHubAppOAuth.appID else { throw ComponentAdapterError.denied }
            try await GitHubAppAPI(access:access,transport:transport,check:check)
                .verify(repository,appID:appID,subject:account.subject,requiring:["pulls.read"])
        }
        let path = try GitHubOperation.post.request(call.input).path
        var result: [CJ] = []
        for page in 1...5 {
            let value = try await send(path,query:[.init(name:"page",value:String(page)),.init(name:"per_page",value:"20")])
            guard let items = value.arrayValue, items.count <= 20 else { throw ComponentAdapterError.failed }
            result += items
            if items.count < 20 { break }
        }
        return result
    }
}

extension ComponentInvocation {
    private func routesGitHub(_ op:CJ, in state:ServerState) -> Bool {
        guard let id = settings["connection"]?.uuid, let row = state.components.connections[id],
              row["origin"] == .string(GitHubOperation.origin) else { return false }
        if row["generation"] != nil { return op["execution"]?["adapter"] != .string("javascript") }
        return binding.entry == "repository" && state.installed?[binding.component]?.manifest.id == "github" &&
            op["id"] == .string("post")
    }

    func reviewGitHubComment(_ op:CJ, state:ServerState) async throws -> GitHubCommentReview? {
        guard op["id"] == .string("post"), routesGitHub(op,in:state) else { return nil }
        let service = try await GitHubService.open(self,op:op,args:input,state:state,child:false,reviewing:true)
        return try await service.review(op)
    }

    func performGitHub(_ op:CJ, args:CJ, state:ServerState, child:Bool) async throws -> CJ? {
        guard routesGitHub(op,in:state) else { return nil }
        let action = try GitHubOperation(op,package:state.installed?[binding.component])
        if action == .post {
            let service:GitHubService, review:GitHubCommentReview
            do {
                guard !child, args == input else { throw ComponentAdapterError.denied }
                service = try await GitHubService.open(self,op:op,args:args,state:state,child:false)
                review = try await service.review(op)
                let receipt = state.components.receipts[id]
                guard receipt?["githubStamp"] == .string(review.stamp),
                      receipt?["githubComment"] == .string(review.key) else { throw ComponentAdapterError.denied }
            } catch {
                // No POST has started. Do not hold an unknown-delivery lock.
                throw ComponentAdapterError.conflict
            }
            return try await service.post(review)
        }
        guard child else { throw ComponentAdapterError.denied }
        let service = try await GitHubService.open(self,op:op,args:args,state:state,child:child)
        return try await service.read(action,args:args)
    }
}
