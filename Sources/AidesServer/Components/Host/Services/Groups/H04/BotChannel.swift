import AidesCore
import CryptoKit
import Foundation

/// A compact, in-memory scheduling hint. It never grants access and is
/// reconstructed from the authenticated row when the server restarts.
struct BotSchedule: Sendable {
    let deadlines: [BotScope: Date]

    init(_ ledger: BotLedger) {
        var dates = [BotScope: Date]()
        for item in ledger.challenges { dates[item.scope] = item.expires }
        for item in ledger.proposals.values { dates[item.scope] = max(dates[item.scope] ?? .distantPast, item.expires) }
        for item in ledger.bindings.values { dates[item.scope] = .distantFuture }
        deadlines = dates.filter { ledger.streams[$0.key.key]?.stopped != true }
    }
}

extension BotScope {
    /// A grant includes the actual connector, package generation, Area epoch,
    /// selected resources, policy and account lease, independently of bot ID.
    static func resolve(_ id: UUID, in state: ServerState) throws -> (BotScope, HostAccount) {
        let connector = try state.activeBinding(id)
        let denied = ComponentAdapterError.denied
        guard connector.kind == .connector, ["discord", "telegram"].contains(connector.entry),
              let package = state.installed?[connector.component], package.manifest.id == "bot-channels",
              let definition = package.definition(connector),
              let read = definition["operations"]?.list.first(where: { $0["id"] == .string("inbox") }),
              read["availability"] == .array([.string("view")]), read["execution"]?["action"] == .string("read"),
              let settings = state.components.settings[id],
              settings["resources"] == .array([.string(connector.entry)]),
              let connection = settings["connection"]?.uuid, let row = state.components.connections[connection],
              let grant = try DataPurposePolicy.grant(for: read, binding: connector, state: state, resource: connector.entry),
              grant.allowed.contains(.display), grant.expiresAt > .now else { throw denied }
        let account = try HostAccount.decode(row)
        guard account.entry == connector.entry, account.id == connection, account.method == "token",
              account.declaration == account.entry, account.scopes.contains("bot.receive"),
              BotKey.validID(account.subject), account.workspace == state.workspaceID,
              account.installation.uuidString == connector.component else { throw denied }
        let epoch = state.componentEpoch(connector)?.uuidString ?? ""
        let authority = try TaskBasis.fingerprint([epoch] + grant.sources.sorted())
        return (BotScope(workspace: account.workspace, area: connector.area, installation: account.installation,
                         connection: connection, generation: account.generation, platform: connector.entry,
                         bot: account.subject, connector: id, authority: authority), account)
    }

    func account(in state: ServerState) throws -> HostAccount {
        guard let connector else { throw ComponentAdapterError.denied }
        let (resolved, account) = try Self.resolve(connector, in: state)
        guard resolved == self else { throw ComponentAdapterError.denied }
        return account
    }
}

extension BotLedger {
    mutating func refresh(in state: ServerState, now: Date) {
        let live = scopes.filter { (try? $0.account(in: state)) != nil }
        prune(now: now, allowed: live)
        for (key, stream) in streams {
            let row = state.components.connections[stream.connection]
            if row?["generation"]?.uuid != stream.generation ||
                (!stream.stopped && !scopes.contains(where: { $0.key == key })) {
                streams[key] = nil
            }
        }
    }
}

private struct BotUnchanged<Value: Sendable>: Error { let value: Value }

enum BotChannel {
    static func read(_ state: ServerState, host: Host) throws -> BotLedger {
        guard let workspace = state.workspaceID, (state.context.sealedBotInbox == nil) == (state.botInboxDigest == nil)
        else { throw ComponentAdapterError.unavailable }
        return try BotVault(directory: host.directory, workspace: workspace).read(state.context.sealedBotInbox)
    }

    /// StateStore rolls the entire change back on validation, encryption or
    /// SQLite failure. A transport must never acknowledge a failed commit.
    static func update<T: Sendable>(host: Host, store: StateStore<ServerState>, publish: Bool = true,
                                    _ body: @Sendable (inout BotLedger, ServerState) throws -> T) async throws -> T {
        do {
            return try await store.update { state in
                try Task.checkCancellation()
                guard let workspace = state.workspaceID else { throw ComponentAdapterError.denied }
                let vault = BotVault(directory: host.directory, workspace: workspace)
                let prior = try read(state, host: host)
                var ledger = prior
                let before = try BotVault.encode(prior)
                ledger.refresh(in: state, now: .now)
                let value = try body(&ledger, state)
                ledger.retireDetached(now: .now)
                let after = try BotVault.encode(ledger)
                guard before != after else { throw BotUnchanged(value: value) }
                let row = try vault.seal(after, initial: state.botInboxDigest == nil)
                try Task.checkCancellation()
                state.context.sealedBotInbox = row
                state.context.botSchedule = BotSchedule(ledger)
                state.botInboxDigest = Data(SHA256.hash(data: row))
                state.context.botPages.retire(from: prior, to: ledger)
                // Deduplicate receipts and stream cursors by the authorized
                // aggregate actually displayed, never by inbox ciphertext.
                let now = Date.now
                for scope in prior.scopes.union(ledger.scopes) {
                    guard let connector = scope.connector, let account = try? scope.account(in: state) else { continue }
                    let send = account.scopes.contains("bot.send")
                    if prior.widgetStatus(scope, sendGranted: send, now: now) !=
                        ledger.widgetStatus(scope, sendGranted: send, now: now) {
                        state.context.widgetSignals[connector] = UUID()
                    }
                }
                if publish {
                    state.revise()
                } else {
                    // Even a checkpoint-only commit may have pruned expired data.
                    if !state.context.appleReviews.isEmpty { state.pruneAppleReviews() }
                    if !state.context.pageResults.isEmpty { state.pruneServicePreviews() }
                }
                return value
            }
        } catch let unchanged as BotUnchanged<T> {
            return unchanged.value
        }
    }

    static func active(host: Host, store: StateStore<ServerState>) async throws -> [HostAccount] {
        let state = await store.snapshot()
        guard state.botInboxDigest != nil, !state.components.connections.isEmpty else { return [] }
        let schedule = try state.context.botSchedule ?? BotSchedule(read(state, host: host))
        var accounts = [UUID: HostAccount]()
        for (scope, deadline) in schedule.deadlines where deadline > .now {
            guard let account = try? scope.account(in: state) else { continue }
            accounts[account.id] = account
        }
        return Array(accounts.values)
    }

    static func prune(host: Host, store: StateStore<ServerState>) async throws {
        guard await store.snapshot().botInboxDigest != nil else { return }
        try await update(host: host, store: store) { _, _ in }
    }

    static func statusRoute(profile: String, origin: String) -> ServiceRoute {
        ServiceRoute(profile: profile, operation: "status", action: "read", origin: origin,
                     endpoint: .specialized, methods: ["token"], scopes: ["bot.receive"],
                     callers: ["widget"], inputs: ["resource"], uses: [.display])
    }

    private static func authorizedScope(_ request: HostRequest, account: HostAccount,
                                        in state: ServerState) throws -> BotScope {
        try state.requirePairedDevice(request.device)
        let (scope, live) = try BotScope.resolve(request.binding.id, in: state)
        guard let target = state.devices?.host, request.target == target,
              live == account, scope.area == request.binding.area,
              let consent = request.purposeGrant, consent.allowed.contains(.display),
              let authorized = try DataPurposePolicy.grant(for: request.operation, binding: request.binding,
                                                          state: state, resource: account.entry),
              authorized.allowed.contains(.display), authorized.expiresAt > .now,
              consent.permits(.display, current: authorized.sources) else { throw ComponentAdapterError.denied }
        return scope
    }

    /// Widgets never enter the View transaction, open a transport or read
    /// credentials. The account, inbox and status grants must all still match.
    static func widget(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        let account = try session.principal()
        let profile = account.entry
        guard request.caller == "widget", request.localModel == nil, let host = request.host,
              route.callers == ["widget"], route.operation == "status", route.action == "read",
              route.profile == profile, route.origin == account.origin, case .specialized = route.endpoint,
              route.methods == ["token"], route.scopes == ["bot.receive"], route.uses == [.display],
              request.profile == profile, request.selector == profile, request.capability == "service",
              request.action == "read", request.operation["id"] == .string("status"),
              request.operation["availability"] == .array([.string("widget")]),
              request.input == .object(["resource": .string(profile)])
        else { throw ComponentAdapterError.denied }
        try session.requireSelectedPurposes()
        try await session.check()
        let state = await request.store.snapshot()
        let scope = try authorizedScope(request, account: account, in: state)
        let ledger = try read(state, host: host)
        let result = ledger.widgetStatus(scope, sendGranted: account.scopes.contains("bot.send"), now: .now)
        try await session.check()
        return result
    }

    static func transact<T: Sendable>(_ session: ServiceSession,
                                      _ body: @Sendable (inout BotLedger, BotScope) throws -> T) async throws -> T {
        let request = session.request
        let account = try session.principal()
        try await session.check()
        guard request.caller == "view", let host = request.host, request.selector == account.entry,
              session.route.profile == account.entry, session.route.scopes.isSubset(of: account.scopes),
              let consent = request.purposeGrant, consent.allowed.contains(.display)
        else { throw ComponentAdapterError.denied }
        return try await update(host: host, store: request.store) { ledger, state in
            let scope = try authorizedScope(request, account: account, in: state)
            if request.action != "read" {
                let reviewer = try BotOutboxPage.reviewer(state.components.receipts[request.id],
                    operation: session.route.operation, origin: request.device, area: scope.area,
                    binding: request.binding.id, generation: request.binding.generation,
                    version: request.binding.version, now: .now)
                try state.requirePairedDevice(reviewer)
            }
            return try body(&ledger, scope)
        }
    }
}
