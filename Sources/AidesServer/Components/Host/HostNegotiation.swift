import AidesCore

extension InstalledComponent {
    /// This advertises wire compatibility, not permission or runtime availability.
    /// A compatible client still needs a live grant for each operation.
    var hostRequirements: CJ {
        Self.hostRequirements(manifest, definitions: definitions)
    }

    static func hostRequirements(_ manifest: ComponentManifest, definitions: [String:CJ]?) -> CJ {
        var required = [String:CJ]()
        for entry in manifest.connectors ?? [] {
            for op in definitions?[entry.entry]?["operations"]?.list ?? [] {
                guard let execution = op["execution"], execution["adapter"] == .string("host") else { continue }
                let key = execution["capability"]?.text ?? ""
                if key == "service", let profile = execution["profile"]?["id"]?.stringValue,
                   ["googledrive","googledriveagent"].contains(profile) {
                    required[HostCapability.driveView] = .int(HostCapability.version)
                }
                let version = execution["version"] ?? .null
                if let existing = required[key], existing != version { required[key] = .null }
                else { required[key] = version }
            }
        }
        return .object(required)
    }

    func requireClient(_ payload:CJ) throws {
        guard HostCapability.accepts(hostRequirements, advertised:payload["hostCapabilities"]) else {
            throw StorageError("This page requires a newer Aides client.")
        }
    }
}
