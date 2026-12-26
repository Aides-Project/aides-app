import AidesCore
import Foundation

protocol DiscordStore: Sendable {
    func checkpoint() async throws -> BotCheckpoint
    func commit(_ events: [BotEvent], checkpoint: BotCheckpoint) async throws -> [BotReceipt]
    func canAcknowledge(_ event: BotEvent, receipt: BotReceipt) async throws -> Bool
    func status(_ status: String, gap: Bool) async throws
}
extension BotReceiver: DiscordStore {}

/// A single socket per BotChannel consumer. Only the last atomically
/// committed sequence is durable, so interrupted dispatches can be replayed.
actor DiscordGateway {
    let api: DiscordAPI
    private let receiver: any DiscordStore
    private var cursor: DiscordCursor?
    private var ready = false
    private var gap: Bool
    private var nextBeat: ContinuousClock.Instant?
    private var interval = Duration.zero
    private var waiting = false
    private var latest: Int?
    private var fresh = false

    private init(api: DiscordAPI, receiver: any DiscordStore, saved: BotCheckpoint) {
        self.api = api
        self.receiver = receiver
        let savedCursor = DiscordCursor(saved)
        cursor = savedCursor
        latest = cursor?.sequence
        gap = saved.gap || (saved.value != nil && savedCursor == nil)
    }

    static func run(_ api: DiscordAPI, receiver: any DiscordStore) async throws {
        try await api.verify()
        let saved = try await receiver.checkpoint()
        let resume = DiscordCursor(saved)
        if resume == nil { try await api.requireIdentifyBudget() }
        let session = DiscordGateway(api: api, receiver: receiver, saved: saved)
        try await DiscordSocket.run(api: api, host: resume?.host ?? "gateway.discord.gg", gateway: session)
    }

    func closed(_ code: UInt16?) async throws -> Never {
        switch code {
        case 4004, 4010, 4011, 4012, 4013, 4014: throw BotPumpFailure.paused
        case 4008: throw BotPumpFailure.retry(seconds: 60)
        case 4003, 4007, 4009:
            _ = try await receiver.commit([], checkpoint: .init(value: nil, gap: true))
            throw BotPumpFailure.retry(seconds: 5)
        default: throw ServiceTransportError.connection
        }
    }

    private func heartbeat(_ socket: DiscordSocket) async throws {
        waiting = true
        let payload = CJ.object(["op": .int(1), "d": latest.map(CJ.int) ?? .null])
        try await socket.write(JSONEncoder().encode(payload))
    }

    /// Also bounds the HTTP upgrade, Hello and authentication handshake.
    /// No heartbeat ACK by the next interval means the connection is stale.
    func monitor(_ socket: DiscordSocket) async throws {
        let start = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            if !ready && now - start >= .seconds(60) { throw ServiceTransportError.timeout }
            guard let due = nextBeat else {
                guard now - start < .seconds(12) else { throw ServiceTransportError.timeout }
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            if now < due {
                // Once authenticated, sleep through the entire idle interval.
                let wake = ready ? due : min(due, start + .seconds(60))
                try await Task.sleep(until: wake, clock: .continuous)
                continue
            }
            guard !waiting else { throw ServiceTransportError.timeout }
            nextBeat = now + interval
            try await heartbeat(socket)
        }
    }

    func accept(_ frame: CJ, socket: DiscordSocket) async throws {
        guard let op = frame["op"]?.intValue, let data = frame["d"] else { throw ServiceTransportError.response }
        if nextBeat == nil {
            guard op == 10, let ms = data["heartbeat_interval"]?.intValue, (1000...120_000).contains(ms)
            else { throw ServiceTransportError.response }
            interval = .milliseconds(ms)
            fresh = cursor == nil
            try await socket.write(JSONEncoder().encode(api.login(resuming: cursor)))
            nextBeat = .now + .milliseconds(Int.random(in: 0..<ms))
            return
        }
        switch op {
        case 11: waiting = false
        case 1:
            nextBeat = .now + interval
            try await heartbeat(socket)
        case 7: throw ServiceTransportError.connection
        case 9:
            if data != .bool(true) { try await closed(4009) }
            throw BotPumpFailure.retry(seconds: 5)
        case 0:
            guard let type = frame["t"]?.stringValue, let seq = frame["s"]?.intValue,
                  (0...9_007_199_254_740_991).contains(seq) else { throw ServiceTransportError.response }
            try await dispatch(type, data: data, sequence: seq)
        default: throw ServiceTransportError.response
        }
    }

    private func dispatch(_ type: String, data: CJ, sequence: Int) async throws {
        var next: DiscordCursor
        if type == "READY" {
            guard !ready, fresh, cursor == nil, data["user"]?["id"] == .string(api.bot),
                  data["user"]?["bot"] == .bool(true), data["application"]?["id"] == .string(api.bot),
                  let session = data["session_id"]?.stringValue, let url = data["resume_gateway_url"]?.stringValue,
                  let new = DiscordCursor(session: session, sequence: sequence, url: url)
            else { throw BotPumpFailure.paused }
            next = new
        } else {
            guard var current = cursor else { throw ServiceTransportError.response }
            if type == "RESUMED", fresh || ready { throw ServiceTransportError.response }
            // Replay precedes RESUMED. Keep outgoing sends blocked while
            // replayed withdrawals are being committed.
            if sequence < current.sequence || (sequence == current.sequence && type != "RESUMED") { return }
            if sequence > current.sequence + 1 { gap = true }
            current.sequence = sequence
            next = current
        }
        latest = sequence
        let interaction = type == "INTERACTION_CREATE" ? DiscordInteraction(data, bot: api.bot, now: .now) : nil
        var deferred = false
        var cooldown: Int?
        if let interaction {
            do { deferred = try await api.deferResponse(interaction) }
            catch BotPumpFailure.retry(let seconds) { cooldown = seconds }
            catch { try await api.check() }
        }
        try await api.check()
        let receipts = try await receiver.commit(interaction.map { [$0.event] } ?? [],
                                                 checkpoint: next.checkpoint(gap: gap))
        cursor = next
        if type == "READY" || type == "RESUMED" {
            try await receiver.status("ready", gap: gap)
            ready = true
        }
        if let cooldown { throw BotPumpFailure.retry(seconds: cooldown) }
        if deferred, let interaction, let receipt = receipts.first,
           try await receiver.canAcknowledge(interaction.event, receipt: receipt) {
            let receiver = self.receiver
            try await api.acknowledge(interaction, receipt: receipt) {
                guard try await receiver.canAcknowledge(interaction.event, receipt: receipt)
                else { throw ComponentAdapterError.denied }
            }
        }
    }
}
