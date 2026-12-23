import AidesCore
import Foundation
@testable import AidesServer

extension ServerState {
    /// Older integration fixtures build their initial bindings directly.
    /// Seed only those fixtures with a paired actor and, for disk handoffs,
    /// a host registration. Network requests always supply the actual actor.
    mutating func saveBinding(_ raw: CJ, registry: ComponentRegistry) throws {
        if app.devices.isEmpty {
            app.devices.append(PairedDevice(name: "Fixture", now: .now.addingTimeInterval(-3600)))
        }
        let actor = devices?.host ?? app.devices[0].id
        if raw["directoryToken"] != nil || raw["fileTokens"] != nil {
            var board = devices ?? DeviceBoard()
            board.host = actor
            if let index = board.profiles.firstIndex(where: { $0.id == actor }) {
                board.profiles[index].verifiedHost = true
            } else {
                var profile = DeviceProfile(actor, alias: "Fixture", enabled: false)
                profile.verifiedHost = true
                board.profiles.append(profile)
            }
            devices = board
        }
        try saveBinding(raw, registry: registry, device: actor)
    }
}
