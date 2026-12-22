/// The page protocol, component host ABI and app release evolve independently.
/// Advertise only protocol versions that this client understands.
package enum HostCapability: String, CaseIterable, Sendable {
    case file, format, account, content, sync, service, system, command, model

    package static let minimum = "0.9.0"
    package static let version = 1
    package static let advertisement = ComponentJSON.object(
        Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, .number(Double(version))) })
    )

    package static func isSync(_ execution: ComponentJSON?) -> Bool {
        execution?["adapter"] == .string("host") && execution?["capability"] == .string("sync") &&
            execution?["version"]?.intValue == version && execution?["action"] == .string("refresh")
    }

    package static func accepts(_ requirements: ComponentJSON, advertised: ComponentJSON?) -> Bool {
        guard let fields = requirements.objectValue else { return false }
        return fields.allSatisfy { key, value in
            HostCapability(rawValue: key) != nil && value.intValue == version && advertised?[key] == value
        }
    }
}
