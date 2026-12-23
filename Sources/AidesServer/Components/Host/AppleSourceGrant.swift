import AidesCore
import Foundation

/// A single device owns the resource. The public selector is always "apple".
/// Neither the component nor the caller receives the underlying capability.
struct AppleSourceGrant: Sendable, Equatable {
    let device: UUID
    let grant: UUID
    let resource: String
    let label: String

    init(settings: CJ, binding: ComponentBinding, profile: String, operation: String,
         cloud: Bool, target: UUID?, state: ServerState) throws {
        guard binding.kind == .connector, binding.generation != nil, binding.enabled,
              settings["resources"]?.strings.contains("apple") == true,
              settings["operations"]?.strings.contains(operation) == true,
              let source = settings["apple"], source["profile"] == .string(profile),
              source["revision"] == .int(binding.version),
              let actions = source["actions"]?.arrayValue, actions.contains(.string(operation)),
              actions.allSatisfy({ $0.stringValue != nil }),
              let allowsCloud = source["cloud"]?.boolValue, !cloud || (binding.eligible && allowsCloud),
              let selected = source["device"]?.uuid, target == nil || selected == target,
              let authority = source["grant"]?.uuid,
              let opaque = source["resource"]?.stringValue, Self.safe(opaque, bytes: 1024),
              !opaque.hasPrefix("/"), !opaque.hasPrefix("~"), !opaque.contains("://"),
              let title = source["label"]?.stringValue, Self.safe(title, bytes: 256)
        else { throw ComponentAdapterError.denied }
        try state.requireDeviceParticipant(selected)
        device = selected
        grant = authority
        resource = opaque
        label = title
    }

    /// A mixed connector can keep its original file, dataset or service
    /// grants. The reserved Apple selector is never an option for those
    /// operations. Older packages may still have a normal resource called apple.
    static func ordinaryResources(_ settings: CJ) -> [String] {
        let names = settings["resources"]?.strings ?? []
        return settings["apple"] == nil ? names : names.filter { $0 != "apple" }
    }

    private static func safe(_ value: String, bytes: Int) -> Bool {
        value.utf8.count <= bytes && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

extension InstalledComponent {
    /// Execution is restricted to an installation admitted by the signed
    /// catalog. Local test archives are supported only by the debug installer.
    func appleProvenance() throws -> String {
        guard let installation, let generation, let digest else { throw ComponentAdapterError.denied }
        var fields = [installation.uuidString, generation.uuidString, digest, manifest.id, manifest.version, source]
        if let github {
            guard github.official, github.version == manifest.version, github.digest == digest, digest == source
            else { throw ComponentAdapterError.denied }
            fields += [String(github.ownerID), String(github.repositoryID), github.repository]
        } else {
            #if DEBUG
            guard try TaskBasis.fingerprint(hashes) == digest else { throw ComponentAdapterError.denied }
            #else
            throw ComponentAdapterError.denied
            #endif
        }
        return try TaskBasis.fingerprint(fields)
    }
}
