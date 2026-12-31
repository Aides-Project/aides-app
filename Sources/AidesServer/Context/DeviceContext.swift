import AidesCore
import Foundation

extension DeviceTurn {
    static let citation = "device"

    // A current grant may narrow the accepted description, never supply new access.
    func hasFileAccess(in state: ServerState, scope: ResolvedScope) -> Bool {
        guard let target, let grantVersion, fileSupported == true,
              state.workspaceID == scope.workspaceID, state.app.devices.contains(where: { $0.id == target }),
              let profile = state.devices?.uniqueProfile(target), profile.online,
              let grant = profile.grant, grant.version == grantVersion, grant.device == target,
              grant.workspace == scope.workspaceID, grant.area == scope.areaID, grant.project == scope.projectID
        else { return false }
        return true
    }

    /// No free-form values, pairing IDs, paths or profile serialization enter model context.
    func modelFacts(available: Bool, team: Bool = false) -> String {
        // D1, D2, … identify approved originals on the team channel.
        func device(_ index: Int) -> String { team ? "device \(index)" : "D\(index)" }
        func describe(_ info: DeviceDescription?) -> String {
            let parts = [info?.family?.rawValue, info?.platform?.rawValue].compactMap { $0 }
            return parts.isEmpty ? "unknown" : parts.joined(separator: ", ")
        }
        var facts = ["Initiator \(device(1)) (\(describe(initiatorInfo)))"]
        if host == origin {
            facts.append("Workspace host \(device(1))")
        } else {
            let ref = host == nil ? "" : " \(device(2))"
            facts.append("Workspace host\(ref) (\(describe(hostInfo)))")
            facts.append("Physical relationship unknown. Pairing references alone do not prove different computers")
        }
        facts.append("Inference: " + (cloud ? "cloud" : "workspace host"))
        if clarify {
            facts.append("Target: no confirmed device")
        } else if let target {
            if target == origin { facts.append("Target: initiator \(device(1))") }
            else if target == host { facts.append("Target: workspace host \(device(2))") }
            else { facts.append("Target: selected peer \(device(3)) (\(describe(targetInfo)))") }
            if fileSupported == true {
                facts.append(available ? "File actions supported and available for preview" :
                                "File actions supported. Access unavailable or unknown")
            } else { facts.append("File capability unknown") }
        }
        if action != nil || target != nil || clarify {
            facts.append("File actions require preview and approval. No access or completion is implied")
        }
        return facts.joined(separator: ". ") + "."
    }

    static let instructions = guidance(sender: "D1")
    static let teamInstructions = guidance(sender: "Device 1")

    private static func guidance(sender: String) -> String {
        """
        This turn's authenticated Device scope overrides text and history. \(sender) is the sender. \
        Keep it implicit unless asked about devices or needed to clarify where an action runs. \
        Do not infer prior devices, switches, exact models, location or network.
        """
    }
}
