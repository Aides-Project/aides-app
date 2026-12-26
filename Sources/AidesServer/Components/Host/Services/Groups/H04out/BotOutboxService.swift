import AidesCore
import Foundation

extension BotOutbox {
    typealias Send = @Sendable (BotPeer, String, @escaping @Sendable () async throws -> Void)
        async throws -> BotDeliveryResult

    static func routes(profile: String, origin: String) -> [ServiceRoute] {
        let target: Set<String> = ["binding", "bot", "sender", "chat", "guild"]
        func route(_ operation: String, _ action: String, _ fields: Set<String>) -> ServiceRoute {
            ServiceRoute(profile:profile, operation:operation, action:action, origin:origin,
                endpoint:.specialized, methods:["token"], scopes:["bot.receive","bot.send"],
                callers:["view"], inputs:fields.union(["resource"]), uses:[.display])
        }
        return [
            route("outbox","read",[]),
            route("subscribe","update",target.union(["event","fields","template","duration"])),
            route("unsubscribe","update",target.union(["subscription"])),
            route("notify","send",target.union(["subscription","event","eventID","body"])),
            route("reply","send",target.union(["eventID","body"]))
        ]
    }

    /// Re-read the gateway's pinned operation, purpose, paired device and
    /// private approval. An inbox event can never manufacture these fields.
    private static func authorize(_ session: ServiceSession) async throws {
        let r = session.request, route = session.route, account = try session.principal()
        try await session.check()
        try route.requirePurposes(r.purposeGrant)
        guard let origin = ["telegram":"https://api.telegram.org", "discord":"https://discord.com"][route.profile],
              let expected = routes(profile:route.profile, origin:origin).first(where:{ $0.operation == route.operation }),
              case .specialized = route.endpoint, r.caller == "view", r.capability == "service",
              r.action == expected.action, r.action == route.action, r.operation["id"] == .string(route.operation),
              r.profile == route.profile, r.binding.entry == route.profile, r.selector == route.profile,
              r.input["resource"] == .string(route.profile), let fields = r.input.objectValue,
              expected.inputs.isSuperset(of:fields.keys), fields.values.allSatisfy({ $0.stringValue != nil }),
              route.scopes == expected.scopes, route.scopes.isSubset(of:account.scopes),
              account.entry == route.profile, account.declaration == route.profile, account.method == "token",
              account.origin == origin, route.origin == origin, !account.expired, account.endpoint == nil,
              !account.privateNetwork, BotKey.validID(account.subject)
        else { throw ComponentAdapterError.denied }
        let state = await r.store.snapshot()
        try state.requirePairedDevice(r.device)
        guard state.workspaceID == account.workspace, let host = state.devices?.host, r.target == host
        else { throw ComponentAdapterError.denied }
        guard route.action != "read" else { return }
        let approver = try BotOutboxPage.reviewer(state.components.receipts[r.id], operation:route.operation,
            origin:r.device, area:r.binding.area, binding:r.binding.id, generation:r.binding.generation,
            version:r.binding.version, now:.now)
        try state.requirePairedDevice(approver)
    }

    static func execute(_ session: ServiceSession, send: Send) async throws -> CJ {
        try await authorize(session)
        let page = BotOutboxPage(operation:session.route.operation,input:session.request.input,approval:session.request.id)
        switch session.route.action {
        case "read":
            return try await BotChannel.transact(session) { ledger, scope in
                BotOutboxPage.projection(ledger,scope:scope,now:.now)
            }
        case "update":
            try await session.beginSpecializedMutation()
            return try await BotChannel.transact(session) { ledger, scope in
                try page.update(&ledger,scope:scope,now:.now)
            }
        case "send":
            let (peer, plan) = try await BotChannel.transact(session) { ledger, scope in
                let now = Date.now
                guard ledger.canSend(scope) else { throw ComponentAdapterError.unavailable }
                let (peer, plan) = try page.prepare(ledger,scope:scope,now:now)
                try ledger.outbox.enqueue(plan,now:now)
                return (peer,plan)
            }
            let result: BotDeliveryResult
            do {
                result = try await send(peer,plan.body) {
                    // Invoked by ServiceTransport on a verified peer, after
                    // provider identity / channel checks and before the POST.
                    try await authorize(session)
                    try await session.beginSpecializedMutation()
                    try await BotChannel.transact(session) { ledger, scope in
                        let now = Date.now
                        guard ledger.canSend(scope) else { throw ComponentAdapterError.unavailable }
                        let (current, fresh) = try page.prepare(ledger,scope:scope,now:now)
                        guard current == peer, fresh.key == plan.key, fresh.body.utf8.elementsEqual(plan.body.utf8)
                        else { throw ComponentAdapterError.denied }
                        try ledger.outbox.claim(fresh,now:now)
                    }
                }
            } catch {
                // Never store transport details or a URL containing a token.
                result = .unknown
            }
            let record = try await BotChannel.transact(session) { ledger, scope in
                _ = try page.target(in:ledger,scope:scope)
                return try ledger.outbox.finish(plan,result:result,now:.now)
            }
            switch record.status {
            case .sent: return record.projection
            case .failed, .rateLimited:
                session.rejectSpecializedMutation()
                return record.projection
            default:
                // The operation gateway must also show unknown, not a green
                // successful invocation. The local outbox holds the details.
                session.uncertainSpecializedMutation()
                throw ComponentAdapterError.unknown
            }
        default: throw ComponentAdapterError.denied
        }
    }
}
