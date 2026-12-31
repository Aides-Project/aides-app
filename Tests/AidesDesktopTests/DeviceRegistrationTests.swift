import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DeviceRegistrationTests {
    private let device = UUID()
    private let start = Date.now
    private let registration = DeviceRegistration()

    private func board(host: UUID? = nil, verified: Bool = false, lastSeen: Date = .now) -> DeviceBoard {
        var board = DeviceBoard()
        board.host = host
        var local = DeviceProfile(device, alias: "Same Mac", now: lastSeen)
        local.verifiedHost = verified
        board.profiles = [local]
        if let host, host != device {
            var other = DeviceProfile(host, alias: "Same Mac")
            other.verifiedHost = true
            board.profiles.append(other)
        }
        return board
    }

    @Test(arguments: [404, 503])
    func coldPollFailureDoesNotTerminateRegistration(_ status: Int) async {
        var attempts: [Bool] = []
        let dropped = await registration.refresh(device: device, local: true) {
            throw ServerError.response(status: status, message: "")
        } register: { proof in
            attempts.append(proof)
            return self.board()
        }
        #expect(dropped == nil && attempts.isEmpty)
        #expect(registration.issue == (status == 404 ? .incompatible : .poll))
        let recovered = await registration.refresh(device: device, local: true) {
            DeviceReply(DeviceBoard())
        } register: { proof in
            attempts.append(proof)
            return self.board(host: self.device, verified: true)
        }
        #expect(recovered != nil && registration.issue == nil)
        #expect(attempts == [true])
    }

    @Test func ordinaryFailureAndSleepRecoveryWithoutSharedFolder() async {
        var attempts: [Bool] = []
        let first = await registration.refresh(device: device, local: false, now: start) {
            DeviceReply(DeviceBoard())
        } register: { proof in
            attempts.append(proof)
            throw ServerError.response(status: 404, message: "")
        }
        #expect(first == nil && registration.issue == .registration)
        for seconds in [4, 8, 13, 19, 3600] {
            let result = await registration.refresh(device: device, local: false,
                now: start.addingTimeInterval(Double(seconds))) {
                DeviceReply(self.board(lastSeen: seconds == 3600 ? .distantPast : .now))
            } register: { proof in
                attempts.append(proof)
                return self.board()
            }
            #expect(result != nil && registration.issue == nil)
        }
        #expect(attempts == [false, false, false, false])
    }

    @Test func probeFollowsOnlyTheLiveTargetAndSamplingGeneration() {
        let host = UUID(), ticket = UUID()
        var devices = board(host: host)
        let identity = devices.profiles[0].samplingID
        let probe = SystemProbe(grant: identity, tickets: [ticket])
        func accepts(_ target: UUID, _ current: SystemProbe) -> Bool {
            DeviceSession.canAnswer(current, device: target, board: devices)
        }
        #expect(accepts(device, probe))
        #expect(!accepts(host, probe))
        #expect(!accepts(device, .init(grant: devices.profiles[1].samplingID, tickets: [ticket])))
        #expect(!accepts(device, .init(grant: identity, tickets: [])))
        #expect(!accepts(device, .init(grant: identity, tickets: [ticket, ticket])))
        devices.profiles.append(DeviceProfile(device, alias: "Duplicate"))
        #expect(!accepts(device, probe))
        devices.profiles.removeLast()
        devices.profiles[0].folderRevision = UUID()
        #expect(accepts(device, probe))
        devices.profiles[0].lastSeen = .distantPast
        #expect(!accepts(device, probe))
        devices.profiles.removeFirst()
        #expect(!accepts(device, probe))
        let replacement = DeviceProfile(UUID(), alias: "Same Mac")
        devices.profiles.append(replacement)
        #expect(!accepts(replacement.id, probe))
        let fresh = SystemProbe(grant: replacement.samplingID, tickets: [UUID()])
        #expect(accepts(replacement.id, fresh))
        devices.host = replacement.id
        #expect(!accepts(replacement.id, fresh))
    }

    @Test func reconnectRequiresCurrentHostBeforeRegistrationAndProbeDelivery() async throws {
        let host = UUID()
        let prior = board(host: host)
        let oldProbe = SystemProbe(grant: prior.profiles[0].samplingID, tickets: [UUID()])
        var reply = DeviceReply(prior)
        reply.systemProbe = oldProbe
        let encoded = try JSONEncoder().encode(reply)
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "folderProtocol")
        let oldWire = try JSONSerialization.data(withJSONObject: fields)
        var attempts = 0
        let denied = await registration.refresh(device: device, local: false) {
            try JSONDecoder().decode(DeviceReply.self, from: oldWire)
        } register: { _ in
            attempts += 1
            return prior
        }
        #expect(denied == nil && registration.readFailed && attempts == 0)

        let current = board(host: host)
        registration.retry()
        let recovered = await registration.refresh(device: device, local: false) {
            DeviceReply(current)
        } register: { _ in
            attempts += 1
            return current
        }
        #expect(recovered != nil && registration.issue == nil && attempts == 1)
        #expect(!DeviceSession.canAnswer(oldProbe, device: device, board: current))
    }

    @Test func proofFailurePreservesPresenceAndBacksOffIndependently() async {
        var attempts: [Bool] = []
        for seconds in [0, 4, 16, 32] {
            let result = await registration.refresh(device: device, local: true,
                now: start.addingTimeInterval(Double(seconds))) {
                DeviceReply(self.board(verified: true))
            } register: { proof in
                attempts.append(proof)
                if proof { throw ServerError.response(status: 404, message: "") }
                return self.board(verified: true)
            }
            #expect(result != nil && registration.issue == .proof)
        }
        #expect(attempts == [true, false, true, false, false])
        registration.retry()
        await registration.waitForNextPoll()
        _ = await registration.refresh(device: device, local: true, now: start.addingTimeInterval(33)) {
            DeviceReply(self.board(verified: true))
        } register: { proof in
            attempts.append(proof)
            return self.board(host: self.device, verified: true)
        }
        #expect(attempts.last == true && registration.issue == nil)
    }

    @Test func existingHostCannotBeReplacedByPeriodicRegistration() async {
        let other = UUID()
        var attempts: [Bool] = []
        for seconds in [0, 16, 32, 3600] {
            _ = await registration.refresh(device: device, local: true,
                now: start.addingTimeInterval(Double(seconds))) {
                DeviceReply(self.board(host: other, verified: seconds != 0))
            } register: { proof in
                attempts.append(proof)
                return self.board(host: other, verified: true)
            }
            #expect(registration.issue == nil)
        }
        #expect(attempts == [false, false, false, false])
        #expect(DeviceRegistration.needsProof(board(host: device), device: device, local: true))
        #expect(!DeviceRegistration.needsProof(board(verified: true), device: device, local: false))
    }

    @Test func wrongResponseOrExpiredLeaseCannotMasqueradeAsSuccess() async {
        var attempts: [Bool] = []
        _ = await registration.refresh(device: device, local: true) {
            DeviceReply(DeviceBoard())
        } register: { proof in
            attempts.append(proof)
            throw ServerError.response(status: 401, message: "")
        }
        #expect(attempts == [true])
        _ = await registration.refresh(device: device, local: true) {
            DeviceReply(DeviceBoard())
        } register: { proof in
            attempts.append(proof)
            if proof { throw ServerError.response(status: 403, message: "") }
            return DeviceBoard()
        }
        #expect(attempts == [true, true, false])
        #expect(registration.issue == .registration)
    }

    @Test func statusLabelsAreLocalized() {
        for (key, value) in ["Paired": "已配对", "Registered": "已登记", "Local proof verified": "本机证明已验证",
                             "Workspace host pending verification": "工作区主机待验证"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == value)
        }
    }
}
