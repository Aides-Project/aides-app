import AidesCore
import Foundation

/// Private workspace state, never projected into component datasets, task
/// history, other bindings or widget sync. Stores no credential.
struct MailStorage: Codable, Sendable {
    struct Local: Codable, Sendable {
        let scope: String
        let revision: UUID
        let modified: Date
        let fields: [String:String]
        var original: Owner?

        func pin(_ id: UUID) -> [String:CJ] {
            ["local":.id(id), "revision":.id(revision)]
        }
    }

    var drafts: [UUID:Local] = [:]

    /// The scope itself remains byte-for-byte compatible with old sealed pins.
    /// Only local references are indexed. A stale binding must never make
    /// the next account its owner, even if its label and address match.
    struct Owner: Codable, Sendable, Equatable {
        let installation: UUID
        let connection: UUID
        let binding: UUID

        init(_ account: HostAccount, binding: ComponentBinding) {
            self.installation = account.installation
            self.connection = account.id
            self.binding = binding.id
        }
    }

    mutating func associate(_ scope: String, with owner: Owner) {
        if owners == nil { owners = [:] }
        owners?[scope] = owner
    }
    var owners: [String:Owner]?

    struct Remote: Codable, Sendable {
        let scope: String
        let origin: MailOrigin?
        let digest: String
    }
    var remote = [String:Remote]()
    var submissions = [UUID:MailSubmission]()

    static func scope(_ session: ServiceSession) throws -> String {
        try scope(session.principal(),binding:session.request.binding)
    }

    static func scope(_ account: HostAccount, binding: ComponentBinding) throws -> String {
        guard let generation = binding.generation else { throw ComponentAdapterError.denied }
        let value = try TaskBasis.fingerprint([account.workspace.uuidString, account.owner.uuidString,
            account.installation.uuidString, account.declaration, account.origin, account.subject,
            account.id.uuidString, account.generation.uuidString, binding.area.uuidString,
            binding.id.uuidString, generation.uuidString, String(binding.version)])
        return account.declaration == "gmail" ? gmailPrefix(account.id) + value : value
    }

    // Keep Google's disconnect purge independent of binding generations
    // and stale Areas. This prefix contains only the local connection key.
    private static func gmailPrefix(_ connection: UUID) -> String { "gmail/" + connection.uuidString + "/" }

    mutating func forgetGmail(_ connection: UUID) {
        let prefix = Self.gmailPrefix(connection)
        owners = owners?.filter { !$0.key.hasPrefix(prefix) }
        drafts = drafts.filter { !$0.value.scope.hasPrefix(prefix) }
        remote = remote.filter { !$0.value.scope.hasPrefix(prefix) }
        submissions = submissions.filter { !$0.value.scope.hasPrefix(prefix) }
    }

    func read(_ input: CJ, scope: String, list: Bool) throws -> CJ {
        if list {
            let items = drafts.filter { $0.value.scope == scope }.sorted { $0.value.modified > $1.value.modified }
                .map { (id, record) -> CJ in
                    var row = record.pin(id)
                    row["subject"] = .string(record.fields["subject"] ?? "")
                    row["modified"] = .string(ISO8601DateFormatter().string(from: record.modified))
                    return .object(row)
                }
            return .object(["status":.string("ok"), "items":.array(items)])
        }
        guard let id = input["local"]?.uuid, let record = drafts[id], record.scope == scope,
              input["revision"]?.uuid == record.revision else { throw ComponentAdapterError.conflict }
        var result = record.fields.mapValues(CJ.string)
        result.merge(record.pin(id)) { _, new in new }
        result["status"] = .string("ok")
        return .object(result)
    }

    mutating func save(_ input: CJ, scope: String, original: Owner? = nil) throws -> CJ {
        let id: UUID
        if input["local"] == .string(""), input["revision"] == .string("") {
            guard drafts.count < 1024, drafts.values.filter({ $0.scope == scope }).count < 50 else {
                throw ComponentAdapterError.limit
            }
            id = UUID()
        } else {
            _ = try read(input, scope: scope, list: false)
            id = try input.identifier("local")
        }
        let fields = try MailCompose(input, local: true).fields
        let record = Local(scope:scope, revision:UUID(), modified:Date(), fields:fields, original:original)
        drafts[id] = record
        var result = record.pin(id)
        result["status"] = .string("verified")
        return .object(result)
    }

    /// Validate again inside the commit, not only when the provider replied.
    /// A pause/resume can leave both the account and binding IDs unchanged.
    static func validateGrant(_ session: ServiceSession, in state: ServerState) throws -> Owner {
        let request = session.request, account = try session.principal()
        try request.checkConnectionLease(in:state)
        guard state.components.connections[account.id] == (try CJ.encoding(account)),
              state.components.settings[request.binding.id] == request.settings,
              try state.activeBinding(request.binding.id).generation == request.binding.generation,
              try state.activeBinding(request.binding.id).version == request.binding.version else {
            throw ComponentAdapterError.denied
        }
        return Owner(account,binding:request.binding)
    }

    private static func writable(_ session: ServiceSession, in state: ServerState) throws -> Self {
        guard state.components.receipts[session.request.id]?["status"] == .string("dispatching")
        else { throw ComponentAdapterError.denied }
        let owner = try validateGrant(session,in:state)
        var storage = state.components.mail ?? Self()
        storage.associate(try scope(session),with:owner)
        return storage
    }

    static func remember(_ record: Remote, key: String, session: ServiceSession) async throws {
        try await session.check()
        try await session.request.store.update { state in
            var storage = try writable(session,in:state)
            guard storage.remote.count < 50000, storage.remote[key] == nil,
                  record.scope == (try scope(session)) else { throw ComponentAdapterError.conflict }
            storage.remote[key] = record
            state.components.mail = storage
        }
    }

    static func offline(_ session: ServiceSession, original: ServiceSession? = nil) async throws -> CJ {
        let request = session.request, scope = try scope(session)
        guard request.caller == "view", session.route.scopes.contains("mail.draft") else {
            throw ComponentAdapterError.denied
        }
        try await session.check()
        if session.route.operation != "localdraft" {
            let current = await request.store.snapshot()
            _ = try validateGrant(session,in:current)
            var storage = current.components.mail ?? Self()
            guard ["smtp","icloudsmtp"].contains(session.route.profile) else {
                return try storage.read(request.input, scope:scope, list:session.route.operation == "localdrafts")
            }
            // A sender's list must not reveal the subject of a reply
            // withdrawn with a separately authorized receiving connection.
            storage.drafts = storage.drafts.filter { _, draft in
                guard draft.scope == scope else { return false }
                guard let pageID = originalPage(draft.fields["source"]) else { return draft.original == nil }
                guard let page = try? current.activeBinding(pageID),
                      let binding = try? current.pageConnector(page),
                      let id = current.components.settings[binding.id]?["connection"]?.uuid else { return false }
                return draft.original.map { $0.binding == binding.id && $0.connection == id } ?? true
            }
            return try storage.read(request.input, scope: scope, list: session.route.operation == "localdrafts")
        }
        return try await request.store.update { state in
            var storage = try writable(session,in:state)
            // A source can be revoked after the last async lease check.
            // Recheck it inside the same transaction that creates the copy.
            if let invocation = request.mailInvocation, invocation.payload["selectionSource"] != nil {
                try state.requirePairedDevice(invocation.device)
                try SelectionSourceGrant.check(invocation.payload, in: state)
            }
            let source = try original.map { try validateGrant($0,in:state) }
            let result = try storage.save(request.input, scope:scope, original:source)
            state.components.mail = storage
            return result
        }
    }
}
