import AidesCore
import Foundation

extension BotChannel {
    static let operations: Set<String> = ["bindcode", "confirm", "inbox", "mute", "unbind", "dismiss"]

    static func routes(profile: String, origin: String) -> [ServiceRoute] {
        func route(_ name: String, _ action: String, _ inputs: Set<String> = []) -> ServiceRoute {
            ServiceRoute(profile: profile, operation: name, action: action, origin: origin, endpoint: .specialized,
                         methods: ["token"], scopes: ["bot.receive"], callers: ["view"],
                         inputs: inputs.union(["resource"]), uses: [.display])
        }
        return [
            route("bindcode", "create"),
            route("confirm", "update", ["proposal", "sender", "chat", "guild", "consent"]),
            route("inbox", "read"),
            route("mute", "update", ["binding", "muted"]),
            route("unbind", "delete", ["binding"]),
            route("dismiss", "delete", ["message"])
        ]
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        try route.requirePurposes(request.purposeGrant)
        guard let origin = ["telegram": "https://api.telegram.org", "discord": "https://discord.com"][route.profile],
              let expected = routes(profile: route.profile, origin: origin).first(where: { $0.operation == route.operation }),
              case .specialized = route.endpoint, route.origin == origin, route.action == expected.action,
              request.action == expected.action, request.profile == route.profile, request.capability == "service",
              request.operation["id"] == .string(route.operation), request.input["resource"] == .string(route.profile),
              let fields = request.input.objectValue, Set(fields.keys) == expected.inputs,
              route.scopes == expected.scopes, route.uses == expected.uses else { throw ComponentAdapterError.denied }
        if route.action != "read" { try await session.beginSpecializedMutation() }
        do {
            return try await transact(session) { ledger, scope in
                try ledger.view(route.operation, scope: scope, input: request.input, now: .now)
            }
        } catch {
            // Local StateStore mutation rolled back before publication.
            if route.action != "read" { session.rejectSpecializedMutation() }
            throw error
        }
    }
}

extension BotLedger {
    mutating func view(_ name: String, scope: BotScope, input: CJ, now: Date) throws -> CJ {
        let denied = ComponentAdapterError.denied
        switch name {
        case "bindcode":
            let (code, expires) = try issue(scope, now: now)
            return .object(["code": .string(code), "expires": .int(Int(expires.timeIntervalSince1970)),
                            "bot": .string(scope.bot), "area": .id(scope.area)])
        case "confirm":
            guard let guild = input["guild"]?.stringValue, let notify = input["consent"]?.boolValue else { throw denied }
            let peer = try BotPeer(sender: input.field("sender"), chat: input.field("chat"), guild: guild.isEmpty ? nil : guild)
            let id = try confirm(input.identifier("proposal"), scope: scope, peer: peer, consent: notify, now: now)
            return .object(["binding": .id(id), "status": .string("bound")])
        case "inbox": return inbox(scope)
        case "mute", "unbind":
            let id = try input.identifier("binding")
            guard bindings[id]?.scope == scope else { throw denied }
            if name == "mute" {
                guard let muted = input["muted"]?.boolValue else { throw denied }
                bindings[id]?.muted = muted
                retireDetached(now: now)
                return .object(["status": .string(muted ? "muted" : "active")])
            }
            bindings[id] = nil
            retireDetached(now: now)
            return .object(["status": .string("removed")])
        case "dismiss":
            let id = try input.identifier("message")
            guard let message = messages[id], bindings[message.binding]?.scope == scope else { throw denied }
            messages[id] = nil
            return .object(["status": .string("removed")])
        default: throw denied
        }
    }

    private func inbox(_ scope: BotScope) -> CJ {
        let stream = streams[scope.key]
        var status = stream?.status ?? (scopes.contains(scope) ? "connecting" : "offline")
        if status == "ready" && !canSend(scope) { status = "offline" }
        let pending: [CJ] = proposals.values.filter { $0.scope == scope }.map { item in
            .object(["id": .id(item.id), "sender": .string(item.peer.sender), "chat": .string(item.peer.chat),
                     "guild": .string(item.peer.guild ?? ""), "consent": .bool(item.consent),
                     "expires": .int(Int(item.expires.timeIntervalSince1970))])
        }
        let linked = bindings.filter { $0.value.scope == scope }
        let targets: [CJ] = linked.values.sorted { $0.since > $1.since }.map { item in
            .object(["id": .id(item.id), "sender": .string(item.peer.sender), "chat": .string(item.peer.chat),
                     "guild": .string(item.peer.guild ?? ""), "consent": .bool(item.consent),
                     "muted": .bool(item.muted), "since": .int(Int(item.since.timeIntervalSince1970))])
        }
        let items = messages.values.filter { linked[$0.binding] != nil }.sorted {
            if $0.received == $1.received { return $0.id.uuidString < $1.id.uuidString }
            return $0.received > $1.received
        }
        // Preserve complete messages, including escape-heavy text, below
        // the paired decision reply limit. Dismissals reveal older entries.
        var rows: [CJ] = []
        var budget = 640 * 1024
        for item in items.prefix(50) {
            guard let peer = linked[item.binding]?.peer else { continue }
            let row = CJ.object(["id": .id(item.id), "binding": .id(item.binding), "sender": .string(peer.sender),
                            "chat": .string(peer.chat), "guild": .string(peer.guild ?? ""), "text": .string(item.text),
                            "expires": .int(Int(item.expires.timeIntervalSince1970)),
                            "received": .int(Int(item.received.timeIntervalSince1970)), "status": .string("received")])
            guard let bytes = try? JSONEncoder().encode(row).count, bytes <= budget else { break }
            rows.append(row)
            budget -= bytes
        }
        return .object(["platform": .string(scope.platform), "bot": .string(scope.bot), "area": .id(scope.area),
                        "status": .string(status), "gap": .bool(stream?.checkpoint.gap ?? false),
                        "updated": .int(Int(stream?.updated.timeIntervalSince1970 ?? 0)), "proposals": .array(pending),
                        "bindings": .array(targets), "messages": .array(rows)])
    }
}
