import AidesCore

extension InstalledComponent {
    /// This advertises wire compatibility, not permission or runtime availability.
    /// A compatible client still needs a live grant for each operation.
    var hostRequirements: CJ {
        Self.hostRequirements(manifest, definitions: definitions)
    }

    static func hostRequirements(_ manifest: ComponentManifest, definitions: [String:CJ]?) -> CJ {
        var required = [String:CJ]()
        for entry in (manifest.views ?? []) + (manifest.widgets ?? []) {
            guard let page = definitions?[entry.entry] else { continue }
            if page["chat"] != nil {
                required[HostCapability.chatSummary] = .int(HostCapability.version)
            }
            if !PlotPresentation.nodes(page).isEmpty {
                required[HostCapability.plotView] = .int(HostCapability.version)
            }
        }
        for entry in manifest.connectors ?? [] {
            for op in definitions?[entry.entry]?["operations"]?.list ?? [] {
                guard let execution = op["execution"], execution["adapter"] == .string("host") else { continue }
                let key = execution["capability"]?.text ?? ""
                let profile = execution["profile"]?["id"]?.stringValue
                if HostCapability.isEcosystemProfile(profile) {
                    required[HostCapability.ecosystemServices] = .int(HostCapability.ecosystemVersion)
                }
                if HostCapability.isGroupProfile(profile) {
                    required[HostCapability.serviceGroups] = .int(HostCapability.version)
                }
                // An older View short-circuits the empty query on the first
                // page and has no way to consume a continuation. Keep legacy
                // OneDrive versions readable with the original service ABI.
                let pagedDrive = profile == "onedrive" && op["id"] == .string("browse") &&
                    op["availability"]?.list.contains(.string("view")) == true &&
                    op["input"]?["properties"]?["offset"]?["type"] == .string("integer") &&
                    op["output"]?["properties"]?["next"]?["type"] == .string("integer")
                if key == "service", profile == "googledrive" || profile == "googledriveagent" || pagedDrive {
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
        let requirements = hostRequirements
        guard HostCapability.accepts(requirements, advertised: payload["hostCapabilities"]),
              requirements[HostCapability.ecosystemServices] == nil ||
                HostCapability.accepts(requirements, advertised: HostCapability.advertisement) else {
            throw StorageError("This page requires a newer Aides client.")
        }
    }
}
