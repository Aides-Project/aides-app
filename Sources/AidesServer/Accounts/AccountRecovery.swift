import AidesCore
import Foundation

/// A record of *prior* choices, never an authorization. Keep the original
/// credential-free connection row and pin settings instead of duplicating
/// configuration, resource paths, provider data, or credential envelopes.
struct AccountRecovery: Codable, Sendable {
    static let googleProfiles: Set<String> = [
        "gmail","gmailagent",DriveUse.view,DriveUse.agent,"blogger","ga4","ga4agent",
        "searchconsole","searchconsoleagent","googlehealth"
    ]
    static let restrictedProfiles = googleProfiles.union(["fastmail"])

    struct Choice: Codable, Sendable, Equatable {
        let id: UUID
        let area: UUID
        let version: Int
        let enabled: Bool
        let digest: String
        let pages: [UUID: Int]

        private static func fingerprint(_ binding: ComponentBinding, state: ServerState) throws -> String {
            var normalized = binding
            normalized.enabled = false
            normalized.version = 0
            normalized.generation = nil
            let fields = [try CJ.encoding(normalized),state.components.settings[binding.id] ?? .null]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return LocalImport.digest(try encoder.encode(fields))
        }

        init(_ binding: ComponentBinding, state: ServerState) throws {
            id = binding.id
            area = binding.area
            version = binding.version
            enabled = binding.enabled
            digest = try Self.fingerprint(binding,state:state)
            var dependents = [UUID:Int]()
            for page in state.bindings ?? [] where [.view,.widget].contains(page.kind) && page.enabled {
                guard page.area == binding.area, page.component == binding.component,
                      state.components.settings[page.id]?["connector"]?.uuid == binding.id,
                      state.components.settings[page.id]?["connectorVersion"]?.intValue == binding.version else { continue }
                dependents[page.id] = page.version
            }
            pages = dependents
        }

        /// Retirement increments the binding version exactly once. Reject
        /// intervening edits even if they re-created an identical display name.
        func matches(_ binding: ComponentBinding, state: ServerState) -> Bool {
            binding.id == id && binding.area == area && !binding.enabled && version < Int.max &&
                binding.version == version + 1 && (try? Self.fingerprint(binding,state:state)) == digest
        }
    }

    let row: CJ
    let installationGeneration: UUID?
    let choices: [Choice]
    var replacement: UUID?

    init(_ connection: UUID, state: ServerState) throws {
        guard let source = state.components.connections[connection],
              source["id"]?.uuid == connection,
              let installation = source["installation"]?.uuid else { throw ComponentAdapterError.denied }
        if let declaration = source["declaration"]?.stringValue, Self.restrictedProfiles.contains(declaration),
           var fields = source.objectValue {
            // The workspace identity already has a provider-scoped proof.
            // Never retain the JMAP account ID or a Google subject here.
            if declaration == "fastmail" {
                let proof = state.accounts.links[connection].flatMap { state.accounts.identities[$0.account]?.proof }
                fields["subject"] = Self.redactedJMAPSubject(source,proof:proof)
            } else {
                fields["subject"] = .string(Self.detached)
            }
            row = try .encoding(HostAccount.decode(.object(fields)))
        } else {
            row = source
        }
        installationGeneration = state.installed?[installation.uuidString]?.generation
        choices = try (state.bindings ?? []).compactMap { binding in
            guard binding.kind == .connector, binding.component == installation.uuidString,
                  state.components.settings[binding.id]?["connection"]?.uuid == connection else { return nil }
            return try Choice(binding,state:state)
        }
    }

    private static let detached = "[detached]"

    // Redacting an unverified or inconsistent legacy ID must never let it
    // acquire the authority of a different mailbox on later sign-in.
    private static func redactedJMAPSubject(_ row: CJ, proof: CJ?) -> CJ {
        guard let workspace = row["workspace"]?.uuid, let subject = row["subject"]?.stringValue,
              JMAPSession.validID(subject), let proof,
              (try? OAuthIdentityNamespace.fastmail.proof(subject:subject,workspace:workspace)) == proof
        else { return .string("[unverified]") }
        return .string(detached)
    }

    /// Earlier versions retained the raw JMAP ID after disconnect. Redact
    /// only a recovery row, never the live grant or the user's chosen label.
    static func redactLegacyFastmail(_ recovery: CJ, connection: UUID, workspace: UUID?, proof: CJ?) -> CJ? {
        guard let workspace, var fields = recovery.objectValue, var row = fields["row"]?.objectValue,
              row["declaration"] == .string("fastmail"), row["origin"] == .string(JMAPSession.origin),
              row["workspace"]?.uuid == workspace, row["id"]?.uuid == connection,
              let subject = row["subject"]?.stringValue, JMAPSession.validID(subject) else { return nil }
        row["subject"] = redactedJMAPSubject(.object(row),proof:proof)
        fields["row"] = .object(row)
        return .object(fields)
    }

    static func sameSubject(_ prior: HostAccount, _ account: HostAccount, proof: CJ?) -> Bool {
        if prior.declaration == "fastmail", !JMAPSession.validID(account.subject) { return false }
        guard restrictedProfiles.contains(prior.declaration), prior.subject == detached else {
            return account.subject.utf8.elementsEqual(prior.subject.utf8)
        }
        guard account.declaration == prior.declaration else { return false }
        let namespace: OAuthIdentityNamespace
        if prior.declaration == "fastmail" {
            guard account.origin == JMAPSession.origin, prior.origin == account.origin,
                  account.entry == "fastmail", prior.entry == account.entry else { return false }
            namespace = .fastmail
        } else if prior.declaration == "googlehealth" {
            namespace = .googleHealth
        } else {
            namespace = OAuthIdentityNamespace(provider:"Google",domain:"google")
        }
        guard let proof, namespace.contains(proof), account.workspace == prior.workspace,
              let fresh = try? namespace.proof(subject:account.subject,workspace:account.workspace)
        else { return false }
        return fresh == proof
    }

    init(from value: CJ) throws {
        self = try JSONDecoder().decode(Self.self,from:JSONEncoder().encode(value))
    }

    /// If the grant shrank, keep only bindings whose complete operation set
    /// still fits. Do not silently rewrite an authorized read/write binding.
    static func permits(_ operation: CJ, old: Set<String>, new: Set<String>, agent: Bool,
                        standard: OAuthServiceProfile? = nil) -> Bool {
        guard !old.isSubset(of:new) else { return true }
        guard let execution = operation["execution"], execution["adapter"] == .string("host") else { return false }
        if execution["capability"] == .string("account") { return true }
        guard let name = operation["id"]?.stringValue, let profile = execution["profile"]?["id"]?.stringValue else { return false }
        if profile.hasPrefix("oauth.v2.") {
            guard let standard, standard.isActive, standard.profileID == profile,
                  standard.permits(new,for:operation) else { return false }
            return !agent || old.filter { $0.hasSuffix(".agent") }.allSatisfy(new.contains)
        }
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == profile && $0.operation == name }
        guard routes.count == 1, let route = routes.first, !route.scopes.isEmpty,
              route.scopes.isSubset(of:new), route.optionalScopes.intersection(old).isSubset(of:new)
        else { return false }
        return !agent || old.filter { $0.hasSuffix(".agent") }.allSatisfy(new.contains)
    }
}
