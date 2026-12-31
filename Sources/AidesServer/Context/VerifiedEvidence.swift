import AidesCore
import Foundation

/// A claim can move between attempts, but a handle or a piece of prompt text cannot.
struct VerifiedEvidence: Codable, Sendable {
    struct Point: Codable, Hashable, Sendable {
        let location: SourceLocation
        let length: Int
        let digest: String

        init(_ location: SourceLocation, _ text: String) {
            self.location = location
            length = text.count
            digest = LocalImport.digest(Data(text.utf8))
        }
    }

    enum Outcome: String, Codable, Sendable {
        case hit, expanded, directoryOnly, noMatch, partial, unavailable
    }

    struct Read: Codable, Sendable {
        let operation: Lookup.Operation
        let target: SourceLocation?
        let fingerprint: String
        let outcome: Outcome
        let points: [Point]
        var automatic = false
        // The legacy key also binds exact ID and order predicates to this
        // request. Old broad results cannot satisfy a narrowed request.
        var titleRestriction: String?
        // A byte position in a verified original, never an attempt's cursor or handle.
        var workspaceStart: Int?
        // Issued only for an exact checked list page in a continuing team.
        var nextTeamOffset: Int?

        /// The two requests have distinct receipt identities. Both prove a
        /// plain prefix; a predicate, projection or sort cannot stand in for it.
        func isFirstPage(limit: Int) throws -> Bool {
            try isPage(offset: 0, limit: limit)
        }

        func isPage(offset: Int, limit: Int) throws -> Bool {
            guard operation == .read_operation, let target else { return false }
            var fields: [String: CJ] = ["limit": .int(limit)]
            func matches() throws -> Bool {
                let lookup = Lookup(op: operation, handle: nil, query: nil, filter: nil, input: .object(fields))
                return try Self.key(lookup, target: target) == fingerprint
            }
            if offset == 0, try matches() { return true }
            fields["offset"] = .int(offset)
            return try matches()
        }

        // Only normalized parameter digests survive. Never save a filter, user text or a handle.
        static func key(_ op: Lookup, target: SourceLocation?) throws -> String {
            let query = (op.query ?? "").precomposedStringWithCompatibilityMapping
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
                .lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let parameter = try op.input.map(TaskBasis.fingerprint) ?? TaskBasis.fingerprint(op.filter)
            if let offset = op.offset, offset > 0 {
                return try TaskBasis.fingerprint([op.op.rawValue, TaskBasis.fingerprint(target), query, String(offset)])
            }
            return try TaskBasis.fingerprint([op.op.rawValue, TaskBasis.fingerprint(target), query, parameter])
        }
    }

    /// The only checkpoint representation of a dependency. No SourceUse.history text,
    /// no paths, and no package contents. Resolve against the *new* authorized view.
    enum Dependency: Codable, Sendable {
        case operation(SourceLocation, Int?)
        case workspace(WorkspaceSource)
        case record(UUID)
        case directory(UUID, Int), excerpt(UUID, Int), full(UUID, Int)
        case skill(UUID, Int), entry(UUID, Int), supplement(UUID, Int, String)
        case note(UUID, Int), history(UUID, String), historyAvailable, memoryAvailable
        case recentChoice(UUID, Int, String)

        init(_ source: SourceUse) throws {
            switch source {
            case let .workspace(locator): self = .workspace(locator)
            case let .operation(location, revision): self = .operation(location, revision)
            case let .document(id, version, .directory): self = .directory(id, version)
            case let .document(id, version, .excerpt): self = .excerpt(id, version)
            case let .document(id, version, .full): self = .full(id, version)
            case let .skill(id, version, .directory): self = .skill(id, version)
            case let .skill(id, version, .entry): self = .entry(id, version)
            case let .skill(id, version, .supplement(name)):
                self = .supplement(id, version, try TaskBasis.fingerprint(name))
            case let .note(id, version): self = .note(id, version)
            case let .recentChoice(id, revision, role, text):
                self = .recentChoice(id, revision, try TaskBasis.fingerprint([role.rawValue, text]))
            case let .history(id, role, text): self = .history(id, try TaskBasis.fingerprint([role.rawValue, text]))
            case .memoryAvailable: self = .memoryAvailable
            case .historyAvailable: self = .historyAvailable
            case let .record(token): self = .record(token)
            case .attachmentStatus, .selectedMessage, .taskQuote:
                // The planner never receives attachments or cross-chat references.
                throw CheckpointError()
            }
        }

        func resolve(in access: TurnAccess) throws -> SourceUse {
            switch self {
            case let .workspace(locator):
                guard access.scope.workspace == locator.workspace, access.local || !locator.localOnly
                else { throw CheckpointError() }
                // TurnAccess.validate rechecks the whole set against the
                // current attempt before restore may reopen any bytes.
                return .workspace(locator)
            case let .record(token):
                guard access.record?.token == token else { throw CheckpointError() }
                return .record(token)
            case let .operation(location, revision): return .operation(location, revision)
            case let .directory(id, version): return .document(id, version, .directory)
            case let .excerpt(id, version): return .document(id, version, .excerpt)
            case let .full(id, version): return .document(id, version, .full)
            case let .skill(id, version): return .skill(id, version, .directory)
            case let .entry(id, version): return .skill(id, version, .entry)
            case let .supplement(id, version, digest):
                let active = try access.catalog.skill(id, version: version)
                guard let name = try active.supplementNames.first(where: { try TaskBasis.fingerprint($0) == digest }) else {
                    throw StorageError("The skill reference changed.")
                }
                return active.use(.supplement(name))
            case let .note(id, version): return .note(id, version)
            case let .recentChoice(id, revision, digest):
                guard access.local, let message = access.history?.planningMessage(id, revision: revision),
                      try TaskBasis.fingerprint([message.role.rawValue, message.text]) == digest else { throw CheckpointError() }
                return .recentChoice(id, revision, message.role, message.text)
            case let .history(id, digest):
                guard let message = access.history?.earlier.first(where: { $0.id == id }),
                      try TaskBasis.fingerprint([message.role.rawValue, message.text]) == digest else {
                    throw StorageError("A previous message changed.")
                }
                return .message(message)
            case .memoryAvailable: return .memoryAvailable
            case .historyAvailable: return .historyAvailable
            }
        }
    }

    struct Record: Codable, Sendable {
        let version: Int
        let task: UUID
        let origin: UUID
        let ceiling: String
        let dependencies: [Dependency]
        let operations: [Read]
    }

    private let record: Record
    private let digest: String

    init(_ request: ContextRequest, consulted: Set<SourceUse>, operations: [Read]) throws {
        record = Record(version: request.permitsContinuedPlanning ? 2 : 1, task: request.taskID, origin: request.origin,
                        ceiling: try TaskBasis.fingerprint(request.basis),
                        dependencies: try consulted.map(Dependency.init), operations: operations)
        digest = try TaskBasis.fingerprint(record)
        try checkReads(for: request)
    }

    func checked(for request: ContextRequest) throws -> Record {
        guard record.version == (request.permitsContinuedPlanning ? 2 : 1),
              record.task == request.taskID, record.origin == request.origin,
              record.ceiling == (try TaskBasis.fingerprint(request.basis)),
              digest == (try TaskBasis.fingerprint(record)) else { throw CheckpointError() }
        try checkReads(for: request)
        return record
    }

    /// Reopening a point must never add a workspace dependency that was
    /// absent from the original read set, even on a legacy checkpoint.
    private func checkReads(for request: ContextRequest) throws {
        // Keep the complete dependency set, including sources no longer
        // visible in a shortened prompt. Only old pins have a lifetime cap.
        guard record.version == 2 || (record.dependencies.count <= 256 && record.operations.count <= 18)
        else { throw CheckpointError() }
        var sources = Set<WorkspaceSource>()
        for dependency in record.dependencies {
            guard case let .workspace(source) = dependency else { continue }
            guard request.basis?.workspaceRead != nil, source.workspace == request.scope.workspaceID,
                  !source.signature.isEmpty, sources.insert(source).inserted else { throw CheckpointError() }
        }
        var fingerprints = Set<String>()
        for read in record.operations {
            guard read.points.count <= 8, fingerprints.insert(read.fingerprint).inserted else { throw CheckpointError() }
            if let next = read.nextTeamOffset {
                guard record.version == 2, request.continuingTeam, read.operation == .read_operation,
                      read.outcome == .hit, read.points.count == 1, (1..<RecordRestriction.maximumRows).contains(next)
                else { throw CheckpointError() }
            }
            if let offset = read.workspaceStart {
                guard record.version == 2, offset >= 0, read.operation == .read_workspace,
                      read.outcome == .expanded || read.outcome == .partial,
                      let target = read.target, target.workspaceSource != nil,
                      read.points.count == 1, read.points.first?.location == target,
                      try Read.key(Lookup(op: .read_workspace, handle: nil, query: nil, filter: nil, offset: offset),
                                   target: target) == read.fingerprint else { throw CheckpointError() }
            }
            for location in [read.target].compactMap({ $0 }) + read.points.map(\.location) {
                guard let source = location.workspaceSource else { continue }
                guard location == source.location, sources.contains(source) else { throw CheckpointError() }
            }
        }
    }
}
