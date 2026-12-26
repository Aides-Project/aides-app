import AidesCore

/// A closed table of real effects. A manifest may narrow callers but cannot
/// downgrade a write or add a caller the handler has not agreed to support.
enum HostContract {
    static func effects(_ capability: HostCapability, _ action: String) -> Set<String>? {
        switch (capability, action) {
        case (.file, "list"), (.file, "read"), (.file, "preview"),
             (.format, "inspect"), (.format, "render"), (.format, "transform"),
             (.account, "status"), (.content, "render"), (.system, "sample"), (.system, "ocr"): ["read"]
        case (.file, "create"): ["create"]
        case (.file, "update"), (.file, "move"): ["update"]
        case (.file, "delete"): ["delete"]
        case (.sync, "refresh"), (.service, "read"): ["read","outbound"]
        case (.service, "create"), (.service, "send"): ["create","outbound"]
        case (.service, "update"): ["update","outbound"]
        case (.service, "delete"): ["delete","outbound"]
        case (.command, "read"): ["read","execute"]
        case (.command, "summary"), (.command, "status"), (.command, "branches"),
             (.command, "history"), (.command, "diff"): ["read"]
        case (.command, "stage"), (.command, "commit"): ["update","execute"]
        case (.model, "generate"): ["execute","outbound"]
        default: nil
        }
    }

    static func permits(_ op: CJ, _ caller: String) -> Bool {
        guard let e = op["execution"], e["adapter"] == .string("host"),
              e["version"]?.intValue == HostCapability.version,
              let capability = HostCapability(rawValue: e["capability"]?.text ?? "") else { return false }
        if let purpose = GoogleDriveContract.reference(op) {
            guard e["profile"]?["id"] == .string(purpose.rawValue), op["connection"] == .string(purpose.rawValue),
                  capability == .service, caller == (purpose == .agent ? "agent" : "view"),
                  op["availability"] == .array([.string(caller)]) else { return false }
        }
        if capability == .apple { return AppleRoute.resolve(op, caller: caller) != nil }
        guard e["profile"]?["id"]?.stringValue?.hasPrefix("apple.") != true,
              let expected = effects(capability, e["action"]?.text ?? ""),
              let actual = op["effects"]?.strings, actual.count == expected.count, Set(actual) == expected,
              op["availability"]?.strings.contains(caller) == true else { return false }
        if e["profile"]?["id"]?.stringValue?.hasPrefix("oauth.") == true {
            return (try? OAuthServiceProfile.validateReference(op)) != nil
        }
        if capability == .command, e["action"] != .string("read") {
            guard e["profile"]?["id"] == .string("git"),
                  caller != "widget" || e["action"] == .string("summary") else { return false }
        }
        switch caller {
        case "view": return true
        case "agent": return capability != .model
        case "widget": return expected == ["read"] || (capability == .service && expected.contains("read"))
        case "automation": return capability == .sync
        default: return false
        }
    }

    static func validate(_ op: CJ, minimum: String, path: String) throws {
        guard try !PackageContract.precedes(minimum, HostCapability.minimum) else {
            throw StorageError("version: \(path)/execution requires " + HostCapability.minimum)
        }
        let invalid = StorageError("operation: \(path)/execution")
        guard let e = op["execution"], let capability = HostCapability(rawValue:e["capability"]?.text ?? ""),
              op["verification"] == nil, op["output"]?["type"] == .string("object") else { throw invalid }
        if capability == .apple, try PackageContract.precedes(minimum, AppleRoute.minimum) {
            throw StorageError("version: \(path)/execution requires " + AppleRoute.minimum)
        }
        if HostCapability.isEcosystemProfile(e["profile"]?["id"]?.stringValue),
           try PackageContract.precedes(minimum, HostCapability.ecosystemMinimum) {
            throw StorageError("version: \(path)/execution requires " + HostCapability.ecosystemMinimum)
        }
        if let profile = e["profile"] {
            guard profile.objectValue?.count == 1, let id = profile["id"]?.stringValue,
                  id.wholeMatch(of: /[a-z][a-z0-9.-]{0,63}/) != nil else { throw invalid }
        }
        let callers = try op.packageArray("availability",path)
        let resources = try op["resources"] == nil ? [] : op.packageArray("resources",path)
        guard !callers.isEmpty, Set(callers).count == callers.count, callers.allSatisfy({ permits(op, $0) }),
              Set(resources).count == resources.count,
              ![.file, .format, .system, .command].contains(capability) || !resources.isEmpty,
              capability != .account || op["connection"] != nil,
              op["connection"] == nil || [.account, .service, .sync].contains(capability) else { throw invalid }
    }
}
