import AidesCore
import Foundation
import Observation

/// One per connection lease. Polling, ordinary presence and local proof have
/// separate retry schedules so a broken helper cannot make the device offline.
@MainActor @Observable
final class DeviceRegistration {
    enum Issue: Equatable {
        case poll, incompatible, registration, proof
    }

    private(set) var issue: Issue?
    private(set) var checking = false
    private(set) var successfulReads = 0
    var readFailed: Bool { issue == .poll || issue == .incompatible }
    @ObservationIgnored private var nextHeartbeat = Date.distantPast
    @ObservationIgnored private var nextProof = Date.distantPast
    @ObservationIgnored private var proofDelay: TimeInterval = 15
    @ObservationIgnored private var retryDelay: TimeInterval = 4
    @ObservationIgnored private var sleep: Task<Void, Never>?
    @ObservationIgnored private var retryRequested = false

    static func needsProof(_ board: DeviceBoard, device: UUID, local: Bool) -> Bool {
        guard local else { return false }
        guard let host = board.host else { return true }
        return host == device && board.profiles.first { $0.id == device }?.verifiedHost != true
    }

    func retry() {
        guard !checking else { return }
        retryRequested = true
        sleep?.cancel()
    }

    func stop() { sleep?.cancel() }

    func waitForNextPoll() async {
        guard !retryRequested, !Task.isCancelled else { return }
        let delay = retryDelay
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
        sleep = task
        await task.value
        sleep = nil
    }

    func refresh(device: UUID, local: Bool, now: Date = .now,
                 poll: () async throws -> DeviceReply,
                 register: (_ prove: Bool) async throws -> DeviceBoard) async -> DeviceReply? {
        guard !checking, !Task.isCancelled else { return nil }
        checking = true
        defer { checking = false }
        if retryRequested {
            nextHeartbeat = .distantPast
            nextProof = .distantPast
            retryRequested = false
        }
        let reply: DeviceReply
        do {
            reply = try await poll()
        } catch is CancellationError { return nil }
        catch {
            switch error {
            case ServerError.response(404, _), ServerError.response(426, _): failure(.incompatible)
            default: failure(.poll)
            }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        successfulReads += 1
        let requiresProof = Self.needsProof(reply.board, device: device, local: local)
        let prove = requiresProof && now >= nextProof
        let present = reply.board.profiles.contains { $0.id == device && $0.online }
        guard prove || !present || now >= nextHeartbeat else {
            succeeded(proofPending: requiresProof)
            return reply
        }
        do {
            let result: DeviceBoard
            do { result = try await register(prove) }
            catch {
                // A proof fallback can repair presence, never negotiate an older protocol.
                if case ServerError.response(426, _) = error { throw error }
                guard prove, !Task.isCancelled, !(error is CancellationError),
                      (error as? ServerError)?.isUnauthorized != true else { throw error }
                result = try await register(false)
            }
            guard !Task.isCancelled else { return nil }
            guard result.profiles.contains(where: { $0.id == device }) else { throw ServerError.invalidResponse }
            nextHeartbeat = now.addingTimeInterval(15)
            let pending = Self.needsProof(result, device: device, local: local)
            if prove && pending {
                nextProof = now.addingTimeInterval(proofDelay)
                proofDelay = min(300, proofDelay * 2)
            }
            succeeded(proofPending: pending)
            return reply
        } catch is CancellationError { return nil }
        catch {
            if case ServerError.response(426, _) = error { failure(.incompatible) }
            else { failure(.registration) }
            return nil
        }
    }

    private func failure(_ reason: Issue) {
        retryDelay = issue == reason ? min(60, retryDelay * 2) : 4
        issue = reason
        nextHeartbeat = .distantPast
    }

    private func succeeded(proofPending: Bool) {
        if !proofPending {
            nextProof = .distantPast
            proofDelay = 15
        }
        issue = proofPending ? .proof : nil
        retryDelay = 4
    }
}

/// A retained snapshot cannot prove presence after a failed read. File
/// permissions and local host proof are independent of the heartbeat.
enum DevicePresence: Equatable {
    case checking, unknown, unregistered, unsupported, online, offline

    init(_ profile: DeviceProfile?, issue: DeviceRegistration.Issue?, current: Bool) {
        if issue == .poll || issue == .incompatible || (issue == .registration && current) {
            self = .unknown
        } else if let profile {
            if profile.version != 1 { self = .unsupported }
            else { self = profile.online ? .online : .offline }
        } else {
            self = .unregistered
        }
    }

    var label: String {
        switch self {
        case .checking: ccText("Checking device status…", "正在核实设备状态…")
        case .unknown: L10n.text("Unknown")
        case .unregistered: ccText("Not registered yet", "尚未登记")
        case .unsupported: ccText("Update required", "需要更新")
        case .online: L10n.text("Online")
        case .offline: L10n.text("Offline")
        }
    }
}

extension Workspace {
    func presence(of id: UUID) -> DevicePresence {
        let profile = files.board.profiles.first { $0.id == id }
        if profile == nil && files.registration.successfulReads == 0 && files.registration.issue == nil {
            return .checking
        }
        return DevicePresence(profile, issue: files.registration.issue, current: id == deviceID)
    }
}
