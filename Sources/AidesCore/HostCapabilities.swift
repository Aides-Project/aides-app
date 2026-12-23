/// The page protocol, component host ABI and app release evolve independently.
/// Advertise only protocol versions that this client understands.
package enum HostCapability: String, CaseIterable, Sendable {
    case file, format, account, content, sync, service, system, command, model, apple

    private static let floor = [0, 8, 0]
    package static let minimum = floor.map(String.init).joined(separator: ".")
    package static let version = 1
    // A debug checkout can exercise the next ABI before packaging catches up.
    // A shipped client and its server must both use the actual product release.
    package static let componentVersion: String = {
        #if DEBUG
        if !supportsHost(AidesVersion.current) { return minimum }
        #endif
        return AidesVersion.current
    }()

    private static func supportsHost(_ release: String, minimum: [Int] = floor) -> Bool {
        let parts = release.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 && parts.allSatisfy { $0 >= 0 } &&
            parts.map(String.init).joined(separator: ".") == release && !parts.lexicographicallyPrecedes(minimum)
    }

    package static let advertisement = capabilities(for: componentVersion)

    package static func capabilities(for release: String) -> ComponentJSON {
        guard supportsHost(release) else { return .object([:]) }
        let supportsApple = supportsHost(release, minimum: AppleRoute.minimumParts)
        let available = allCases.filter { $0 != .apple || supportsApple }
        return .object(Dictionary(uniqueKeysWithValues: available.map { ($0.rawValue, .number(Double(version))) }))
    }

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
