import Foundation

/// Independent capabilities. Neither kind of inference implies the other;
/// an index, an embedding and retaining the original are separate decisions.
enum DataPurpose: String, CaseIterable, Codable, Sendable {
    case display, localModel, cloudModel, storage, index, vector, automation

    static func destination(caller: String, local: Bool?) -> Self? {
        switch (caller, local) {
        case ("view", nil), ("widget", nil): .display
        case ("agent", true): .localModel
        case ("agent", false): .cloudModel
        case ("automation", nil): .automation
        default: nil
        }
    }
}

/// A server-side ceiling, never a bearer grant. Keep this with the derived
/// value, not in component JSON. A consumer must independently resolve every
/// live fingerprint. The fingerprints include the policy, not just an ID.
struct DataPurposeGrant: Codable, Equatable, Sendable {
    let allowed: Set<DataPurpose>
    let sources: Set<String>
    let expiresAt: Date

    init(source: String, expiresAt: Date, platform: Set<DataPurpose>, user: Set<DataPurpose>,
         resource: Set<DataPurpose>, selection: Set<DataPurpose>, sensitivity: Set<DataPurpose>) {
        self.init(allowed: platform.intersection(user).intersection(resource)
            .intersection(selection).intersection(sensitivity), sources: [source], expiresAt: expiresAt)
    }

    private init(allowed: Set<DataPurpose>, sources: Set<String>, expiresAt: Date) {
        self.allowed = !sources.isEmpty && !sources.contains("") ? allowed : []
        self.sources = sources
        self.expiresAt = expiresAt
    }

    func permits(_ purpose: DataPurpose, current: Set<String>, now: Date = Date()) -> Bool {
        now < expiresAt && !sources.isEmpty && !sources.contains("") &&
            sources.isSubset(of: current) && allowed.contains(purpose)
    }

    func restricted(to selection: Set<DataPurpose>) -> Self {
        Self(allowed: allowed.intersection(selection), sources: sources, expiresAt: expiresAt)
    }

    /// For inseparable results only. For a list of independent snippets, filter
    /// each snippet before constructing the downstream prompt or document.
    static func combining(_ inputs: [Self]) -> Self {
        guard let first = inputs.first else {
            return Self(allowed: [], sources: [], expiresAt: .distantPast)
        }
        var uses = first.allowed
        var sources = first.sources
        var expiry = first.expiresAt
        for input in inputs.dropFirst() {
            uses.formIntersection(input.allowed)
            sources.formUnion(input.sources)
            expiry = min(expiry, input.expiresAt)
        }
        return Self(allowed: uses, sources: sources, expiresAt: expiry)
    }
}
