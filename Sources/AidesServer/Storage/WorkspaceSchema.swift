import AidesCore
import Foundation

/// The public snapshot has compatibility projections. None belong in storage.
@propertyWrapper
struct StoredApplication: Codable, Sendable {
    var wrappedValue: AppState

    init(wrappedValue: AppState) { self.wrappedValue = wrappedValue }

    init(from decoder: Decoder) throws {
        wrappedValue = try AppState(from: decoder)
        guard wrappedValue.tasks.isEmpty else { throw StorageError("Unexpected second run store.") }
    }

    func encode(to encoder: Encoder) throws {
        guard wrappedValue.tasks.isEmpty else { throw StorageError("Client summaries cannot be persisted.") }
        try wrappedValue.encodeFields(to: encoder, includingClient: false)
    }
}

/// Retired operations and unverifiable associations are opaque data. They have
/// no path into the scheduler, conversation retrieval or the client task list.
struct LegacyArchive: Codable, Sendable {
    var tasks: [LegacyWorkspaceValue] = []
    var fields: [String: LegacyWorkspaceValue] = [:]
    var blockedIDs = Set<UUID>()
    var blockedChats = Set<UUID>()

    var hasContent: Bool {
        !tasks.isEmpty || !blockedIDs.isEmpty || !blockedChats.isEmpty || fields.values.contains(where: \.hasContent)
    }

    func references(_ id: UUID) -> Bool {
        if blockedChats.contains(id) || fields["computerRuns"]?.hasContent == true { return true }
        guard case let .array(schedules) = fields["schedules"] else { return false }
        return schedules.contains {
            guard case let .object(entry) = $0, case let .string(chat) = entry["threadID"] else { return false }
            return UUID(uuidString: chat) == id
        }
    }
}

private struct MessageIndex {
    struct Entry {
        let chat: UUID
        let project: UUID?
        let index: Int
        let message: Message
    }
    var entries = [UUID: Entry]()
    var ambiguous = Set<UUID>()

    init(_ chats: [Chat]) {
        let repeated = Set(Dictionary(grouping: chats, by: \.id).filter { $0.value.count > 1 }.keys)
        for chat in chats {
            for (index, message) in chat.messages.enumerated() {
                let entry = Entry(chat: chat.id, project: chat.projectID, index: index, message: message)
                if entries.updateValue(entry, forKey: message.id) != nil || repeated.contains(chat.id) {
                    ambiguous.insert(message.id)
                }
            }
        }
    }

    func input(_ run: Run) -> Entry? {
        guard !ambiguous.contains(run.inputMessageID), !ambiguous.contains(run.id),
              let input = entries[run.inputMessageID], input.chat == run.chatID, run.matches(input.message) else { return nil }
        if run.status == .completed {
            guard let output = entries[run.id], output.chat == input.chat,
                  output.index == input.index + 1, output.message.role == .assistant else { return nil }
        } else if entries[run.id] != nil { return nil }
        return input
    }
}

/// Progress transactions do not rewrite the main snapshot. Fence a claimed
/// task before it can save a continuation, including during a retry. Terminal
/// tasks lose checkpoints. Operation receipts and references to copied
/// values must still survive a reopen, so an older writer cannot drop them.
struct TaskStorageFence: Sendable {
    private var active = Set<UUID>()
    private var hasDurableDependencies = false
    var required: Bool { hasDurableDependencies || !active.isEmpty }

    mutating func observe(_ run: Run, request: ContextRequest?) {
        guard !hasDurableDependencies, case .frozen = run.authority, request?.attemptID != nil else { return }
        if run.operationSeal != nil || request?.echoOrigins != nil || request?.echoDigest != nil {
            hasDurableDependencies = true
            active.removeAll()
        } else if run.status.isTerminal {
            active.remove(run.id)
        } else {
            active.insert(run.id)
        }
    }
}

extension ServerState: WorkspaceMigration {
    // Distinct disk formats keep older hosts from silently dropping either
    // ledger. Grant validation always uses the original permission format.
    static let homeSchema = 10
    static let homeEditSchema = 11
    static let taskSchema = 12
    static let taskEditSchema = 13
    static let homeTaskSchema = 14
    static let homeTaskEditSchema = 15

    static func permissionFormat(_ version: Int) -> Int {
        switch version {
        case homeSchema, taskSchema, homeTaskSchema: componentSchema
        case homeEditSchema, taskEditSchema, homeTaskEditSchema: componentEditSchema
        default: version
        }
    }

    private func validateHomeStorage() throws {
        guard let workspaceID, homeAgent?.workspace == workspaceID,
              homeEventLinks?.values.allSatisfy({ $0.workspace == workspaceID }) != false else {
            throw StorageError("Home preferences could not be verified. The workspace was preserved.")
        }
    }

    mutating func protectWorkspaceStorage() throws {
        let home = homeAgent != nil || homeEventLinks != nil
        if home { try validateHomeStorage() }
        guard schemaVersion == Self.componentSchema || schemaVersion == Self.componentEditSchema else { return }
        let edit = schemaVersion == Self.componentEditSchema
        switch (home, context.taskStorage.required) {
        case (true, true): schemaVersion = edit ? Self.homeTaskEditSchema : Self.homeTaskSchema
        case (true, false): schemaVersion = edit ? Self.homeEditSchema : Self.homeSchema
        case (false, true): schemaVersion = edit ? Self.taskEditSchema : Self.taskSchema
        case (false, false): break
        }
    }

    /// Check the Home ledger here. Task rows are loaded and checked later.
    mutating func restoreWorkspaceStorage() throws -> Bool {
        let disk = schemaVersion
        switch disk {
        case Self.homeSchema, Self.homeEditSchema, Self.homeTaskSchema, Self.homeTaskEditSchema:
            try validateHomeStorage()
        default: break
        }
        schemaVersion = Self.permissionFormat(disk)
        return disk == Self.taskSchema || disk == Self.taskEditSchema ||
            disk == Self.homeTaskSchema || disk == Self.homeTaskEditSchema
    }

    private struct Header: Decodable {
        struct Components: Decodable {
            let pauseMigrationVersion: Int?
        }
        let components: Components?
        let schemaVersion: Int?
        let editRevisions: [UUID: UUID]?
        let editFolders: [UUID: ProjectEditGrant]?
    }

    static func migrate(_ payload: Data, rows: [String: Data]) throws -> Data? {
        let old: Data
        let header = try AppJSON.decoder().decode(Header.self, from: payload)
        let version = header.schemaVersion.map(Self.permissionFormat)
        let migrated = version == Self.componentSchema || version == Self.componentEditSchema
        guard header.components?.pauseMigrationVersion == (migrated ? 1 : nil) else {
            throw StorageError("Unsupported component permissions. Update Aides before reopening this workspace.")
        }
        if version == Self.editSchema || version == Self.componentEditSchema {
            guard let revisions = header.editRevisions, !revisions.isEmpty else {
                throw StorageError("Missing project access revisions.")
            }
            for (project, grant) in header.editFolders ?? [:] {
                guard grant.project == project, grant.binding.revision == revisions[project],
                      grant.binding.version == ProjectEditBinding.currentVersion else {
                    throw StorageError("Inconsistent project access revision.")
                }
                try grant.binding.access.validate()
            }
            return nil
        }
        guard header.editFolders == nil, header.editRevisions == nil else {
            throw StorageError("Unexpected project edit authority in a legacy workspace.")
        }
        if let version {
            if version == Self.currentSchema || version == Self.componentSchema { return nil }
            guard (2...5).contains(version) else {
                throw StorageError("Unsupported Aides workspace version. Update Aides before opening this workspace.")
            }
            old = payload
        } else { old = try V1Upgrade(payload, rows: rows).encoded() }
        let decoder = AppJSON.decoder()
        if version == 5 {
            // This writer already owns presentation and private context rows.
            // Do not run the destructive pre-presentation projection on them.
            var state = try decoder.decode(Self.self, from: old)
            return try state.upgradeAreaAccess()
        }
        // No pre-v5 writer had the authority to create a presentation or
        // artifact. Preserve old text verbatim, including fenced examples.
        guard !rows.keys.contains(where: { $0.hasPrefix("artifact:") || $0.hasPrefix("cards:") }) else {
            throw StorageError("Unexpected presentation data in a legacy workspace.")
        }
        decoder.userInfo[.legacyChatProjection] = true
        if version == 4 {
            var state = try decoder.decode(Self.self, from: old)
            return try state.upgradeAreaAccess()
        }
        guard var root = try JSONSerialization.jsonObject(with:old) as? [String:Any],
              root["accounts"] == nil, root["accountRetirements"] == nil else {
            throw StorageError("Invalid legacy workspace.")
        }
        let prototype = root["schemaVersion"] as? Int == 2
        if prototype {
            guard root["components"] == nil else { throw StorageError("Invalid prototype workspace.") }
            root["components"] = try JSONSerialization.jsonObject(with:AppJSON.encoder().encode(ComponentWorkspace()))
        }
        root["accounts"] = try JSONSerialization.jsonObject(with:AppJSON.encoder().encode(WorkspaceAccounts()))
        var result = try decoder.decode(ServerState.self,from:JSONSerialization.data(withJSONObject:root))
        if prototype { try result.quarantinePrototype() }
        // Older hosts reject the new version before writing any rows.
        result.indexLegacyMailScopes()
        try result.migrateAccounts()
        return try result.upgradeAreaAccess()
    }

    private mutating func upgradeAreaAccess() throws -> Data {
        // Preserve all historical rows, including expired and revoked entries.
        // Never resolve a field, dereference a dataset or infer cloud consent.
        if let shares = components.shares, !shares.isEmpty {
            let key = "components.shares"
            guard legacy.fields[key] == nil else {
                throw StorageError("Conflicting historical field shares. The workspace was preserved.")
            }
            legacy.fields[key] = try AppJSON.decoder().decode(
                LegacyWorkspaceValue.self, from: AppJSON.encoder().encode(shares)
            )
        }
        components.shares = nil
        // Pre-v6 writers cannot mint references or enqueue a handoff.
        workspaceSourceKey = WorkspaceSourceAuth.newKey()
        handoffs = nil
        guard runs.allSatisfy({ $0.handoffID == nil && $0.handoffDigest == nil }) else {
            throw StorageError("Unexpected handoff in a legacy workspace.")
        }
        schemaVersion = Self.currentSchema
        return try AppJSON.encoder().encode(self)
    }

    @discardableResult
    func validateRuns() throws -> TaskStorageFence {
        var fence = TaskStorageFence()
        let index = MessageIndex(app.chats)
        var ids = Set<UUID>()
        var inputs = Set<UUID>()
        var pendingQueueLinks = [UUID: RunFollowUp]()
        for run in runs {
            guard ids.insert(run.id).inserted, inputs.insert(run.inputMessageID).inserted,
                  run.status != .scheduled, run.status != .waitingApproval,
                  let origin = index.input(run) else { throw StorageError("Invalid run or message association.") }
            let request = context.requests[run.id]
            try run.checkAuthority(request)
            fence.observe(run, request: request)
            if let pending = request?.pendingFollowUpAttemptID {
                guard run.status == .queued, let previous = request?.attemptID, previous != pending else {
                    throw StorageError("Invalid pending attempt.")
                }
            }
            if request?.followUps != nil || request?.queuedAfter != nil || request?.queueHistoryRevision != nil ||
                pendingQueueLinks[run.id] != nil {
                try validateFollowUps(for: run, request: request, original: origin.message, links: &pendingQueueLinks)
            }
            if let request {
                guard request.scope.workspaceID == workspaceID, request.cutoff <= app.revision,
                      request.cutoff >= 0, legacyAttempts?[run.id] == nil else {
                    throw StorageError("Invalid run scope or history boundary.")
                }
                if let basis = request.basis, try TaskBasis.fingerprint(origin.message) != basis.originDigest {
                    throw StorageError("Changed run input.")
                }
            }
        }
        guard pendingQueueLinks.isEmpty else { throw StorageError("Missing queued reply.") }
        return fence
    }
}

private struct V1Upgrade {
    typealias Object = [String: Any]

    /// Restrict conversion to fields used by actual replies. In particular a
    /// conversation discriminator alone did not rule out a Toolkit operation.
    private struct Reply: Decodable {
        static let keys: Set<String> = [
            "id", "title", "threadID", "projectID", "modelID", "kind", "instruction", "result", "error", "status",
            "createdAt", "updatedAt", "approvedCloud", "cloudCredentialRevision", "cloudPreferenceRevision"
        ]
        let id: UUID
        let threadID: UUID
        let projectID: UUID?
        let modelID: UUID?
        let instruction: String
        let result: String?
        let error: String?
        let status: WorkStatus
        let createdAt: Date
        let updatedAt: Date
        let approvedCloud: Bool
        let cloudCredentialRevision: Int?
        let cloudPreferenceRevision: Int?
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try AppJSON.decoder().decode(type, from: JSONSerialization.data(withJSONObject: object, options: .fragmentsAllowed))
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(value))
    }

    private var root: Object
    private var archive = LegacyArchive()
    private var runs = [Run]()

    init(_ payload: Data, rows: [String: Data]) throws {
        guard var root = try JSONSerialization.jsonObject(with: payload) as? Object,
              root["runs"] == nil, root["legacy"] == nil, root["schemaVersion"] == nil,
              var app = root["app"] as? Object, let tasks = app.removeValue(forKey: "tasks") as? [Object],
              let mapping = root.removeValue(forKey: "replyMessages") as? [String], mapping.count.isMultiple(of: 2),
              let threads = app["threads"] as? [Object] else {
            throw StorageError("Unrecognized legacy workspace.")
        }
        self.root = root
        let keep: Set<String> = ["app", "workspaceID", "installed", "bindings", "documents", "refinementModelID",
            "refinementEpoch", "automaticEpochs", "disabledMemory", "contextRevision", "tokenOwners",
            "legacyAttempts", "pendingChatAttachments", "cloudCredentialIDs"]
        for (name, value) in root where !keep.contains(name) {
            archive.fields[name] = try Self.decode(LegacyWorkspaceValue.self, value)
            self.root.removeValue(forKey: name)
        }
        if let schedules = app.removeValue(forKey: "schedules") {
            archive.fields["schedules"] = try Self.decode(LegacyWorkspaceValue.self, schedules)
        }
        self.root["app"] = app
        let index = MessageIndex(try Self.decode([Chat].self, threads))
        try preserveMessageFields(threads)
        var requests = [UUID: ContextRequest]()
        for (key, data) in rows where key.hasPrefix("request:") {
            let request = try AppJSON.decoder().decode(ContextRequest.self, from: data)
            try request.validateFormat()
            requests[request.taskID] = request
        }
        try convert(tasks, mapping: mapping, index: index, requests: requests)
    }

    private mutating func preserveMessageFields(_ threads: [Object]) throws {
        var retired = [LegacyWorkspaceValue]()
        let keys: Set<String> = ["scheduleSuggestion", "toolkitSuggestion", "toolkitMailSuggestion", "hasComputerObservation"]
        for thread in threads {
            for message in thread["messages"] as? [Object] ?? [] {
                var values = message.filter { keys.contains($0.key) }
                guard !values.isEmpty else { continue }
                values["id"] = message["id"]
                values["threadID"] = thread["id"]
                retired.append(try Self.decode(LegacyWorkspaceValue.self, values))
                if let text = message["id"] as? String, let id = UUID(uuidString: text) { archive.blockedIDs.insert(id) }
            }
        }
        if !retired.isEmpty { archive.fields["messages"] = .array(retired) }
    }

    private mutating func convert(_ tasks: [Object], mapping: [String], index: MessageIndex,
                                  requests: [UUID: ContextRequest]) throws {
        var links = [UUID: UUID]()
        var ambiguous = Set<UUID>()
        var owners = [UUID: UUID]()
        for i in stride(from: 0, to: mapping.count, by: 2) {
            guard let task = UUID(uuidString: mapping[i]), let input = UUID(uuidString: mapping[i + 1]) else {
                throw StorageError("Invalid legacy message reference.")
            }
            if links.updateValue(input, forKey: task) != nil { ambiguous.insert(task) }
            if let other = owners.updateValue(task, forKey: input) { ambiguous.formUnion([task, other]) }
        }
        var seen = Set<UUID>()
        for raw in tasks {
            if let id = (raw["id"] as? String).flatMap(UUID.init(uuidString:)), !seen.insert(id).inserted {
                ambiguous.insert(id)
            }
        }
        var accepted = Set<UUID>()
        for raw in tasks {
            let id = (raw["id"] as? String).flatMap(UUID.init(uuidString:))
            if let id, !ambiguous.contains(id), let origin = links[id],
               let run = try Self.convert(raw, origin: origin, index: index, request: requests[id]) {
                runs.append(run)
                accepted.insert(id)
            } else {
                archive.tasks.append(try Self.decode(LegacyWorkspaceValue.self, raw))
                if let id { archive.blockedIDs.insert(id) }
                if let chat = (raw["threadID"] as? String).flatMap(UUID.init(uuidString:)) {
                    archive.blockedChats.insert(chat)
                }
            }
        }
        var orphaned = [LegacyWorkspaceValue]()
        for i in stride(from: 0, to: mapping.count, by: 2) {
            if let id = UUID(uuidString: mapping[i]), accepted.contains(id) { continue }
            orphaned += [.string(mapping[i]), .string(mapping[i + 1])]
            if let id = UUID(uuidString: mapping[i + 1]) { archive.blockedIDs.insert(id) }
        }
        if !orphaned.isEmpty { archive.fields["replyMessages"] = .array(orphaned) }
    }

    private static func convert(_ raw: Object, origin: UUID, index: MessageIndex,
                                request: ContextRequest?) throws -> Run? {
        guard raw["kind"] as? String == "conversation",
              raw.allSatisfy({ Reply.keys.contains($0.key) || $0.value is NSNull ||
                  ($0.key == "sharedMemories" && ($0.value as? [Any])?.isEmpty == true) }),
              let old = try? decode(Reply.self, raw), old.status != .scheduled, old.status != .waitingApproval,
              let input = index.entries[origin], old.projectID == nil || old.projectID == input.project,
              input.message.text.utf8.elementsEqual(old.instruction.utf8) else { return nil }
        var run = Run(chatID: old.threadID, input: input.message, modelID: old.modelID, authority: .init(request),
                      approvedCloud: old.approvedCloud, now: old.createdAt, id: old.id)
        run.updatedAt = old.updatedAt
        run.status = old.status
        run.error = old.error
        run.cloudCredentialRevision = old.cloudCredentialRevision
        run.cloudPreferenceRevision = old.cloudPreferenceRevision
        guard index.input(run) != nil, (try? run.checkAuthority(request)) != nil else { return nil }
        if let basis = request?.basis, try TaskBasis.fingerprint(input.message) != basis.originDigest { return nil }
        if run.status == .completed {
            guard let result = old.result, let answer = index.entries[run.id],
                  answer.message.text.utf8.elementsEqual(result.utf8) else { return nil }
        } else if old.result != nil { return nil }
        return run
    }

    func encoded() throws -> Data {
        var current = root
        current["schemaVersion"] = 2
        current["runs"] = try Self.json(runs)
        current["legacy"] = try Self.json(archive)
        return try JSONSerialization.data(withJSONObject: current)
    }
}
