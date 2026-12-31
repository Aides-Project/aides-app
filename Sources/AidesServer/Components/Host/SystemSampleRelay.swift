import AidesCore
import Foundation

/// One-shot, target-only reads hitch a ride on the existing authenticated
/// device poll. No durable jobs, grants inherited from file operations, or
/// independent polling loop. A disconnected peer never becomes a host read.
actor SystemSampleRelay {
    static let shared = SystemSampleRelay()

    private struct Ticket {
        let server: ObjectIdentifier
        let device: UUID
        let grant: UUID
        let deadline: ContinuousClock.Instant
        let check: @Sendable () async throws -> Void
        var claimed = false
        var result: SystemSample?
    }
    private var pending = [UUID:Ticket]()

    func sample(_ request: HostRequest, selected: SystemSelection) async throws -> SystemSample {
        guard pending.count < 64 else { throw ComponentAdapterError.limit }
        let nonce = UUID()
        let deadline = ContinuousClock.now.advanced(by:.seconds(8))
        pending[nonce] = Ticket(server:ObjectIdentifier(request.store), device:selected.device,
            grant:selected.grant, deadline:deadline, check:request.check)
        defer { pending[nonce] = nil }
        while ContinuousClock.now < deadline {
            try await Task.sleep(for:.milliseconds(100))
            guard let ticket = pending[nonce] else { throw ComponentAdapterError.denied }
            if let result = ticket.result { return result }
        }
        throw ComponentAdapterError.unavailable
    }

    func poll(_ call:DeviceCall, from device:UUID, in store:StateStore<ServerState>,
              board:DeviceBoard) async throws -> SystemProbe? {
        if pending.isEmpty && call.systemDelivery == nil { return nil }
        guard board.host != device,
              let profile = board.uniqueProfile(device), profile.online else {
            if call.systemDelivery != nil { throw ComponentAdapterError.denied }
            return nil
        }
        let grant = profile.samplingID
        func matches(_ ticket:Ticket) -> Bool {
            ticket.server == ObjectIdentifier(store) && ticket.device == device &&
                ticket.grant == grant && ticket.deadline > .now && ticket.result == nil
        }
        if let delivery = call.systemDelivery {
            let ids = delivery.probe.tickets
            guard delivery.probe.grant == grant, (1...16).contains(ids.count),
                  Set(ids).count == ids.count, delivery.sample.valid(at:.now) else {
                throw ComponentAdapterError.denied
            }
            var accepted = false
            for id in ids {
                guard let ticket = pending[id], matches(ticket), ticket.claimed else { continue }
                do { try await ticket.check() }
                catch { pending[id] = nil; continue }
                guard let active = pending[id], active.claimed, matches(active) else { continue }
                pending[id]?.result = delivery.sample
                accepted = true
            }
            guard accepted else { throw ComponentAdapterError.denied }
            return nil
        }
        var ids = [UUID]()
        for (id,ticket) in pending where matches(ticket) && !ticket.claimed {
            do { try await ticket.check() }
            catch { pending[id] = nil; continue }
            guard let active = pending[id], !active.claimed, matches(active) else { continue }
            pending[id]?.claimed = true
            ids.append(id)
            if ids.count == 16 { break }
        }
        return ids.isEmpty ? nil : SystemProbe(grant:grant, tickets:ids)
    }
}
