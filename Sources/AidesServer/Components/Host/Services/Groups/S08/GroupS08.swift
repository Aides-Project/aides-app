import AidesCore
import Foundation

enum GroupS08: ServiceAdapter {
    static let routes = BloggerIntent.routes

    static func intent(_ session: ServiceSession) throws -> BloggerIntent {
        let request = session.request, route = session.route
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard route.profile == "blogger", request.profile == "blogger", request.binding.entry == "blogger",
              request.operation["connection"] == .string("blogger"), request.operation["id"] == .string(route.operation),
              account.entry == "blogger", account.declaration == "blogger", account.method == "oauth",
              account.origin == BloggerIntent.origin, !account.expired, account.endpoint == nil, !account.privateNetwork,
              account.installation.uuidString == request.binding.component, request.conditional == nil,
              try session.endpoint().url().absoluteString == BloggerIntent.origin
        else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,try TaskBasis.fingerprint(request.binding),
            try TaskBasis.fingerprint(request.settings)])
        return try BloggerIntent(route.operation,input:request.input,selector:request.selector,
            settings:request.settings,caller:request.caller,scopes:account.scopes,subject:account.subject,binding:binding)
    }

    /// Preparing a decision must not fetch provider content or send user text.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where: { request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let session = try await route.authorize(request,transport:.init())
        let intent = try intent(session)
        let draft = try BloggerDraft(request.input)
        _ = try await BloggerGate.shared.verify(intent.version,selection:intent.selection(draft))
        return try draft.review(intent,account:session.principal().name,now:.now)
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        let intent = try intent(session)
        guard request.localModel == nil else { throw ComponentAdapterError.denied }
        try await session.check()
        let state = await request.store.snapshot()
        if request.caller == "widget" {
            guard intent.operation == "queue" else { throw ComponentAdapterError.denied }
            let tile = try state.bloggerTile(device: request.device, binding: request.binding.id,
                                             resource: intent.blog, operation: request.operation)
            guard tile.display.grant.sources == request.purposeGrant?.sources else { throw ComponentAdapterError.denied }
            return tile.counts.data
        }
        // A View data source is not an approved action. Fail before creating
        // the API client, reading an OAuth credential or attempting refresh.
        guard request.caller == "view", let row = state.components.receipts[request.id],
              row["source"] == .string("view"), row["serviceView"] == .bool(true),
              row["status"] == .string("dispatching"), row["operation"] == .string(intent.operation),
              row["device"] == .id(request.device), row["binding"] == .id(request.binding.id),
              row["approver"]?.uuid != nil, row["chatGesture"] == nil
        else { throw ComponentAdapterError.denied }
        let generation = try session.principal().generation
        let gate = BloggerGate.shared
        let api = BloggerAPI(intent:intent) { command,path,query,headers in
            try route.requirePurposes(request.purposeGrant)
            try await gate.check(generation)
            try await session.check()
            let response = try await session.send(command,path:path,query:query,headers:headers,limit:1 << 20)
            if [429,503].contains(response.status) { await gate.delay(generation,retry:response.retryAfter) }
            if [400,401,403,404,422,429].contains(response.status) {
                switch command {
                case .post,.patch,.bloggerPublish: session.rejectSpecializedMutation()
                default: break
                }
            }
            return response
        }
        let result: CJ
        if intent.operation == "compare" { result = try await api.compare(gate) }
        else if route.action == "read" { result = try await api.read() }
        else { result = try await gate.write(api) }
        try await session.check()
        try route.requirePurposes(request.purposeGrant)
        return result
    }
}
