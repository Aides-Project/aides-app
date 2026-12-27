import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DevicePresenceTests {
    @Test(arguments: [404, 503])
    func lostReadOverridesBothFreshAndStaleProfilesUntilRecovery(_ status: Int) async {
        let workspace = Workspace(preview: true)
        let local = PairedDevice(name: "Local"), remote = PairedDevice(name: "Remote")
        workspace.deviceID = local.id
        workspace.state.devices = [local, remote]
        workspace.files.board.profiles = [
            DeviceProfile(local.id, alias: "", enabled: false),
            DeviceProfile(remote.id, alias: "", enabled: true, now: .distantPast)
        ]
        let registration = workspace.files.registration
        #expect(workspace.presence(of: UUID()) == .checking)
        #expect(workspace.presence(of: local.id) == .online)
        #expect(workspace.presence(of: remote.id) == .offline)
        _ = await registration.refresh(device: local.id, local: false) {
            throw ServerError.response(status: status, message: "")
        } register: { _ in
            Issue.record("Must not register after a failed read")
            return DeviceBoard()
        }
        #expect(registration.successfulReads == 0 && registration.readFailed)
        for id in [local.id, remote.id, UUID()] {
            #expect(workspace.presence(of: id) == .unknown)
            #expect(workspace.presence(of: id).label == L10n.text("Unknown"))
        }
        registration.retry()
        let board = workspace.files.board
        _ = await registration.refresh(device: local.id, local: false) {
            DeviceReply(board)
        } register: { _ in board }
        #expect(workspace.presence(of: local.id) == .online)
        #expect(workspace.presence(of: remote.id) == .offline)
        #expect(workspace.presence(of: UUID()) == .unregistered)
        #expect(registration.successfulReads == 1 && !registration.readFailed)
    }

    @Test func registrationFailureIsLocalAndProofDoesNotChangePresence() {
        let profile = DeviceProfile(UUID(), alias: "", enabled: false)
        #expect(!profile.available)
        #expect(DevicePresence(profile, issue: .proof, current: true) == .online)
        #expect(DevicePresence(profile, issue: .registration, current: true) == .unknown)
        #expect(DevicePresence(profile, issue: .registration, current: false) == .online)
        let newer = DeviceProfile(profile.id, alias: "", enabled: true, version: 2)
        #expect(DevicePresence(newer, issue: nil, current: false) == .unsupported)
    }
}
