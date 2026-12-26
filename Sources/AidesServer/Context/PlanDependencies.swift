import AidesCore
import AidesExecution
import Foundation

/// Private, attempt-local evidence. A model block can be derived from many sources,
/// and a source can matter to a reply without having a visible citation.
enum SourceUse: Hashable, Sendable {
    enum DocumentUse: Hashable, Sendable { case directory, excerpt, full }
    enum MethodUse: Hashable, Sendable { case directory, entry, supplement(String) }
    case document(UUID, Int, DocumentUse)
    case operation(SourceLocation, Int?)
    case skill(UUID, Int, MethodUse)
    case note(UUID, Int)
    case history(UUID, MessageRole, String)
    case summary(UUID, Int)
    case selectedMessage(UUID)
    case record(UUID)
    case attachmentStatus(UUID)
    case memoryAvailable, historyAvailable

    static func message(_ message: Message) -> Self {
        .history(message.id, message.role, message.text)
    }
}

extension TurnCatalog.Skill {
    func use(_ access: SourceUse.MethodUse) -> SourceUse { .skill(binding.id, binding.version, access) }
}

extension TurnCatalog.Resource {
    func use(_ access: SourceUse.DocumentUse) -> SourceUse { .document(document.id, document.version, access) }
}

struct PlanDependencies: Sendable {
    var local = true
    var deviceOperation = false
    var mail = false
    var canvasRevision: CanvasRevisionGrant?
    var scopeRevision: Int?
    var taskID: UUID?
    var attemptID: UUID?
    var explicitReference: UUID?
    var inherited = Set<UUID>()
    var standing = Set<String>()
    var lookup = Set<SourceUse>()
    var mandatory = Set<SourceUse>()
    var blocks = [String: Set<SourceUse>]()
    var history = [UUID: SourceUse]()

    var uses: Set<SourceUse> {
        blocks.values.reduce(into: lookup.union(mandatory).union(history.values)) { $0.formUnion($1) }
    }

    /// An explicit selection already in recent history is included once.
    /// Its entire pair must survive both initial and template-based fitting.
    func keepsReference(in input: ModelContext) -> Bool {
        guard let id = explicitReference else { return true }
        return input.history.contains { $0.sourceMessageID == id } || input.blocks.contains {
            $0.kind == .reference && blocks[$0.citation]?.contains(.selectedMessage(id)) == true
        }
    }

    /// Retain effects of previous lookups, but remove any *unused* optional input
    /// and its replay restriction when a budget or template drops it.
    mutating func fit(_ input: ModelContext, trace: inout ContextTrace) throws {
        let keys = Set(input.blocks.map(\.citation))
        let messages = Set(input.history.compactMap(\.sourceMessageID))
        blocks = blocks.filter { keys.contains($0.key) }
        history = history.filter { messages.contains($0.key) }
        let inheritedRestriction = !inherited.isDisjoint(with: messages)
        let oneTurn = explicitReference != nil || !lookup.isEmpty || !input.attachments.isEmpty
        // Coarse role facts are reconstructed for each message, never replayed as a source.
        let evidence = deviceOperation ? keys : keys.subtracting([DeviceTurn.citation])
        trace.restricted = oneTurn || !evidence.isEmpty || inheritedRestriction
        let onlyStanding = !evidence.isEmpty && evidence.isSubset(of: standing)
        trace.localReplayRevision = local && !oneTurn && onlyStanding ? scopeRevision : nil
        if trace.sources.contains(where: { !keys.contains($0.id) }) {
            trace.omissions.append("Optional context trimmed to fit.")
            trace.sources.removeAll { !keys.contains($0.id) }
        }
        trace.estimatedBytes = try input.inputBytes()
    }

    /// Validate from each actual dependency to the latest authorized object.
    /// No PDF/CSV parsing, file hash checks or dependent catalog traversal for a greeting.
    func validate(_ request: ContextRequest, state: ServerState, registry: ComponentRegistry,
                  verifyFiles: Bool = true) throws {
        guard let scopeRevision else { return } // Auxiliary calls have their own policy.
        guard request.taskID == taskID, request.attemptID == attemptID, attemptID != nil,
              scopeRevision == request.scope.revision else { throw StorageError("This plan belongs to another attempt.") }
        if mail {
            guard state.context.mail[request.taskID]?.active(request.taskID,in:state) == true else {
                throw StorageError("Private access expired. Select the source again.")
            }
        }
        let needed = uses
        guard !needed.isEmpty else { return }
        let access = try TurnAccess(request, state: state, registry: registry, local: local,
                                    validating: needed)
        try access.validate(needed, verifyFiles: verifyFiles)
    }
}

private extension SourceUse {
    var usesHistory: Bool {
        switch self {
        case .history, .historyAvailable, .summary: true
        default: false
        }
    }
}

/// A short-lived view for one synchronous read batch or dispatch check.
/// No state reference, model credentials or user-supplied paths enter the readers.
struct TurnAccess {
    let catalog: TurnCatalog
    let history: ChatHistory?
    let reference: Message?
    let summaries: [UUID: TurnSummary]
    let priorAttachment: UUID?
    let fullDocuments: Set<UUID>
    let local: Bool

    let gateway: OperationGateway
    let scope: OperationScope
    let expiry: ContinuousClock.Instant
    let lookupAllowed: Bool
    let selectedSkill: UUID?
    let record: RecordEvidence.Entry?

    func check(_ registry: ComponentRegistry) throws {
        try Task.checkCancellation()
        guard gateway.registry.workspace == registry.workspace, ContinuousClock.now < expiry else {
            throw StorageError("The operation scope has expired.")
        }
    }

    init(_ request: ContextRequest, state: ServerState, registry: ComponentRegistry, local: Bool,
         validating uses: Set<SourceUse>? = nil, discover: Bool = true) throws {
        let gateway = OperationGateway(registry: registry)
        self.gateway = gateway
        expiry = .now + LookupLimits.callDuration
        guard let work = state.runs.first(where: { $0.id == request.taskID }),
              let chat = state.app.chats.first(where: { $0.id == work.chatID }) else {
            throw StorageError("The operation does not belong to this chat or model.")
        }
        self.local = local
        lookupAllowed = local || request.selection?.lookup == true
        selectedSkill = request.selection?.skill
        record = try RecordEvidence.shared.read(request,state:state,local:local)
        fullDocuments = Set(request.selection?.documents ?? [])
        var filter = uses.map(TurnCatalog.Filter.init)
        if !discover {
            filter = TurnCatalog.Filter([])
            filter?.notes = nil
        }
        (scope, catalog) = try gateway.runCatalog(for: request, in: state, local: local, checking: filter)
        reference = try state.selectedReference(request, local: local)
        let includeHistory = uses?.contains(where: \.usesHistory) != false
        let includeAttachments = uses?.contains(where: {
            if case .attachmentStatus = $0 { return true }
            return false
        }) != false
        if !includeHistory && !includeAttachments {
            priorAttachment = nil
            history = nil
            summaries = [:]
            return
        }
        guard let index = chat.messages.firstIndex(where: { $0.id == request.origin && $0.role == .user }) else {
            throw StorageError("Missing original message.")
        }
        priorAttachment = includeAttachments ? chat.messages.prefix(index).last { $0.attachments?.isEmpty == false }?.id : nil
        if includeHistory {
            history = ChatHistory(state, chat: chat, before: index, work: work, local: local)
            let old = Set(history?.earlier.map(\.id) ?? [])
            summaries = old.isEmpty ? [:] : state.context.summaries.filter {
                local && $0.value.chatID == chat.id && old.contains($0.value.user) &&
                    $0.value.revision <= request.cutoff && state.context.forgotten[$0.value.user] == nil
            }
        } else {
            history = nil
            summaries = [:]
        }
    }

    func validate(_ uses: Set<SourceUse>, verifyFiles: Bool) throws {
        let changed = StorageError("A source or its authorization changed. Review the selection and send a new message.")
        var verified = Set<UUID>()
        var messages = [UUID: Message]()
        if let history {
            for message in history.recent + history.earlier { messages[message.id] = message }
        }
        for use in uses {
            try Task.checkCancellation()
            switch use {
            case let .operation(location, revision):
                let entry = try catalog.operation(location)
                guard lookupAllowed, revision == nil || entry.revision == revision else { throw changed }
            case let .document(id, version, access):
                guard access != .full || fullDocuments.contains(id) else { throw changed }
                _ = try catalog.resource(id, version: version)
                if verifyFiles, access != .directory, verified.insert(id).inserted {
                    try gateway.verify(use, in: self)
                }
            case let .skill(id, version, access):
                let skill = try catalog.skill(id, version: version)
                switch access {
                case .directory: break
                case .entry:
                    if verifyFiles { try gateway.verify(use, in: self) }
                case .supplement(let name):
                    guard local, skill.supplementNames.contains(name) else { throw changed }
                    if verifyFiles { try gateway.verify(use, in: self) }
                }
            case let .note(id, version):
                guard catalog.notes.contains(where: { $0.id == id && $0.version == version }) else { throw changed }
            case let .history(id, role, text):
                guard let message = messages[id], message.role == role, message.text == text else { throw changed }
            case let .summary(id, revision):
                guard summaries[id]?.revision == revision else { throw changed }
            case let .record(token):
                guard record?.token == token else { throw changed }
            case let .selectedMessage(id):
                guard reference?.id == id else { throw changed }
            case let .attachmentStatus(id):
                guard local, priorAttachment == id else { throw changed }
            case .memoryAvailable:
                guard catalog.notes.contains(where: { $0.type != .instruction }) else { throw changed }
            case .historyAvailable:
                guard history?.earlier.isEmpty == false else { throw changed }
            }
        }
    }
}

extension ServerState {
    func selectedReference(_ request: ContextRequest, local: Bool) throws -> Message? {
        guard let id = request.selection?.reference else { return nil }
        guard local, let chat = app.chats.first(where: { $0.messages.contains { $0.id == id } }),
              chat.archivedAt == nil, let message = chat.messages.first(where: { $0.id == id && $0.role != .system }),
              MemoryWorkspaceAdapter.canReference(id, in: self),
              try request.basis?.allows(reference: message, in: resolve(chat)) != false else {
            throw StorageError("Selected message is unavailable. Review the selection and send a new message.")
        }
        return message
    }
}
