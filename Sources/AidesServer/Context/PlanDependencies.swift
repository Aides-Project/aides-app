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
    case workspace(WorkspaceSource)
    case skill(UUID, Int, MethodUse)
    case note(UUID, Int)
    case history(UUID, MessageRole, String)
    case taskQuote(SourceLocation, MessageRole, String, UUID?)
    case recentChoice(UUID, Int, MessageRole, String)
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

extension WorkspaceMessageOrder {
    /// Older clients may mix chats. Keep each chat in the slots the caller
    /// picked for it, and reorder only within those slots. No cross-chat clock.
    /// Authentication and permission checks still apply to every original.
    static func grouped(_ sources: [WorkspaceSource], in state: AppState) -> [WorkspaceSource]? {
        guard (2...8).contains(sources.count), let first = sources.first,
              sources.allSatisfy({ $0.workspace == first.workspace }) else { return nil }
        var slots = [UUID: [Int]]()
        for (index, source) in sources.enumerated() where source.kind == .message {
            guard let id = source.chat, source.messageAuthor != nil else { return nil }
            slots[id, default: []].append(index)
        }
        guard slots.count > 1 || (slots.values.first?.count ?? 0) > 1 else { return nil }
        var result = sources
        for (id, indices) in slots {
            if indices.count == 1, let index = indices.first {
                let source = sources[index]
                guard let chat = state.chats.first(where: { $0.id == id && $0.archivedAt == nil }),
                      chat.messages.contains(where: { $0.id == source.id && $0.role.rawValue == source.position })
                else { return nil }
                continue
            }
            guard let sorted = resolve(indices.map { sources[$0] }, in: state) else { return nil }
            for (index, source) in zip(indices, sorted) { result[index] = source }
        }
        return result
    }
}

struct PlanDependencies: Sendable {
    var local = true
    var projectTool: ProjectToolOffer.Dispatch?
    var deviceOperation = false
    var document: WorkingDocument.Delivery?
    var composition: String?
    var toolOriginalLocations = [String: SourceLocation]()
    var toolDocumentSources = [String: [WorkingDocument.Fragment]]()
    var mail = false
    var serviceReceipt: UUID?
    var canvasRevision: CanvasRevisionGrant?
    var scopeRevision: Int?
    var taskID: UUID?
    var attemptID: UUID?
    var explicitReference: UUID?
    var orderedMessagePicks: [WorkspaceSource]?
    var inherited = Set<UUID>()
    var localPairs = [UUID: ChatHistory.LocalPair]()
    private(set) var replayParents: [UUID: String]?
    var standing = Set<String>()
    var lookup = Set<SourceUse>()
    var mandatory = Set<SourceUse>()
    var blocks = [String: Set<SourceUse>]()
    var history = [UUID: SourceUse]()
    // A smaller rendering of the same checked, recent originals. A
    // proposal retains its role and the original pair dependency.
    typealias CompactEntry = (source: SourceLocation, text: String, label: String, role: MessageRole, choice: UUID?)
    var authored = [CompactEntry]()
    static let olderChatNotice = "The cloud model received earlier exchanges from this chat in place of some recent ones."
    var decisionGroup = Set<UUID>()

    mutating func compactTask(in input: ModelContext, trace: inout ContextTrace,
                              budget: ContextBudget? = nil) -> ModelContext {
        guard !authored.isEmpty, input.history.isEmpty else { return input }
        defer { authored.removeAll() }
        guard local, input.localOnly, !input.blocks.contains(where: { $0.kind == .history }) else { return input }
        let quotes = authored.enumerated().map { index, original in
            ContextBlock(.history, citation: "R\(trace.sources.count + index + 1)",
                         label: original.label, text: original.text)
        }
        let keys = quotes.map(\.citation)
        guard Set(input.blocks.map(\.citation)).isDisjoint(with: keys) else { return input }
        // Reaching this point required dropping the entire protected group.
        // Keep the originals atomic on any further template retry as well.
        let compact = input.including(input.blocks + quotes, localOnly: true, removalOrder: keys)
            .prioritizing(citations: Set(keys), messages: [])
        guard budget?.accommodates(compact) != false else { return input }
        for (quote, original) in zip(quotes, authored) {
            blocks[quote.citation] = [.taskQuote(original.source, original.role, original.text, original.choice)]
            trace.sources.append(.init(id: quote.citation, kind: .history,
                location: original.source, label: original.label))
        }
        if authored.contains(where: { $0.role == .assistant }) {
            trace.omissions.append("Optional context trimmed to fit.")
        } else {
            trace.omissions.append("Retained the user's task and revisions without the assistant replies.")
        }
        return compact
    }

    var uses: Set<SourceUse> {
        blocks.values.reduce(into: lookup.union(mandatory).union(history.values)) { $0.formUnion($1) }
    }

    /// A workspace selection cannot be replaced by the same ID in recent
    /// history, another version or a derived hint during template fitting.
    func keepsReference(in input: ModelContext) -> Bool {
        for use in mandatory {
            guard case .workspace = use else { continue }
            guard input.blocks.contains(where: { $0.kind == .reference && blocks[$0.citation]?.contains(use) == true })
            else { return false }
        }
        guard let id = explicitReference else { return true }
        return input.history.contains { $0.sourceMessageID == id } || input.blocks.contains {
            $0.kind == .reference && blocks[$0.citation]?.contains(.selectedMessage(id)) == true
        }
    }

    /// Retain effects of previous lookups, but remove any *unused* optional input
    /// and its replay restriction when a budget or template drops it.
    mutating func fit(_ input: ModelContext, trace: inout ContextTrace) throws {
        let keys = Set(input.blocks.map(\.citation))
        if var sent = document {
            sent.fragments = sent.fragments.filter { keys.contains($0.key) }
            document = sent
        }
        toolOriginalLocations = toolOriginalLocations.filter { keys.contains($0.key) }
        toolDocumentSources = toolDocumentSources.filter { keys.contains($0.key) }
        let messages = Set(input.history.compactMap(\.sourceMessageID))
        blocks = blocks.filter { keys.contains($0.key) }
        history = history.filter { messages.contains($0.key) }
        if !decisionGroup.isEmpty {
            let kept = decisionGroup.filter { id in
                messages.contains(id) || trace.sources.contains {
                    $0.kind == .history && $0.location.id == id && keys.contains($0.id)
                }
            }
            // A retry can drop the complete group, never one side of it.
            guard kept.isEmpty || kept == decisionGroup else { throw ModelExecutionError.inputLimit }
            decisionGroup = kept
        }
        if !local {
            // Describe what survived fitting, never an earlier draft of a retry.
            trace.omissions.removeAll { $0 == Self.olderChatNotice }
            if !decisionGroup.isEmpty { trace.omissions.append(Self.olderChatNotice) }
        }
        let inheritedRestriction = !inherited.isDisjoint(with: messages)
        let oneTurn = explicitReference != nil || !lookup.isEmpty || !input.attachments.isEmpty ||
            mandatory.contains { if case .workspace = $0 { return true }; return false }
        // Coarse role facts are reconstructed for each message, never replayed as a source.
        let evidence = deviceOperation ? keys : keys.subtracting([DeviceTurn.citation])
        trace.restricted = oneTurn || !evidence.isEmpty || inheritedRestriction
        let onlyStanding = !evidence.isEmpty && evidence.isSubset(of: standing)
        let derived = messages.contains { localPairs[$0]?.derived == true }
        trace.localReplayRevision = local && !oneTurn && onlyStanding && !derived ? scopeRevision : nil
        replayParents = nil
        let other = evidence.subtracting(standing)
        if local && !oneTurn && !mail && !deviceOperation && (derived || !other.isEmpty) {
            replayParents = parents(for: other, messages: messages)
        }
        trace.localHistory = replayParents
        let facts = Set(input.blocks.compactMap { block -> UUID? in
            guard block.kind == .memory, standing.contains(block.citation),
                  let uses = blocks[block.citation], uses.count == 1, case let .note(id, _) = uses.first
            else { return nil }
            return id
        })
        trace.localMemory = facts.isEmpty || (trace.localReplayRevision == nil && replayParents == nil) ? nil : facts
        if trace.sources.contains(where: { !keys.contains($0.id) }) {
            trace.omissions.append("Optional context trimmed to fit.")
            trace.sources.removeAll { !keys.contains($0.id) }
        }
        trace.estimatedBytes = try input.inputBytes()
    }

    /// Only retained same-chat history blocks can join ordinary recent
    /// pairs here. One unknown dependency closes this route for the turn.
    private func parents(for keys: Set<String>, messages: Set<UUID>) -> [UUID: String]? {
        // A retained child already requires its parents to pass replay.
        // Keep only the uncovered children plus directly cited originals.
        // Ordinary recent messages continue under their existing policy.
        var ids = Set<UUID>()
        var covered = Set<UUID>()
        for id in messages {
            guard let pair = localPairs[id], pair.reply == id, pair.derived else { continue }
            ids.insert(id)
            if let links = pair.parents { covered.formUnion(links.keys) }
        }
        ids.subtract(covered)
        // Only a checked cross-window group gives an ordinary recent
        // turn a direct edge. Never retain the rest of the recent window.
        ids.formUnion(decisionGroup)
        for key in keys {
            guard let uses = blocks[key], uses.count == 1 else { return nil }
            switch uses.first {
            case let .history(id, _, _): ids.insert(id)
            case let .taskQuote(source, _, _, choice):
                ids.insert(source.id)
                // An assistant definition depends on the adjacent user
                // choice as well, including after any subsequent fitting.
                if let choice { ids.insert(choice) }
            default: return nil
            }
        }
        guard let taskID else { return nil }
        var replies = Set<UUID>()
        for id in ids {
            guard let pair = localPairs[id] else { return nil }
            replies.insert(pair.reply)
        }
        return ChatHistory.LocalPair.links(replies, to: taskID, in: localPairs)
    }

    /// Validate from each actual dependency to the latest authorized object.
    /// No PDF/CSV parsing, file hash checks or dependent catalog traversal for a greeting.
    func validate(_ request: ContextRequest, state: ServerState, registry: ComponentRegistry,
                  verifyFiles: Bool = true, input: ModelContext? = nil) throws {
        guard let scopeRevision else {
            // Auxiliary calls have their own policy and cannot inherit workspace evidence.
            if uses.contains(where: { if case .workspace = $0 { return true }; return false }) {
                throw OperationGateway.Denied()
            }
            return
        }
        guard request.taskID == taskID, request.attemptID == attemptID, attemptID != nil,
              scopeRevision == request.scope.revision else { throw StorageError("This plan belongs to another attempt.") }
        if let interval = request.selection?.reviewedInterval {
            guard !local, interval.chat == request.scope.chatID, request.selection?.validIntervalPicks == true,
                  let orderedMessagePicks, orderedMessagePicks == request.selection?.workspaceSources,
                  try MemoryWorkspaceAdapter().reviewedSources(interval, device: request.deviceID, state: state) == orderedMessagePicks
            else { throw StorageError("Review this conversation range again.") }
            if request.basis?.sourceLimits != nil {
                guard let chat = state.app.chats.first(where: { $0.id == interval.chat }),
                      let original = chat.messages.first(where: { $0.id == request.origin }) else {
                    throw StorageError("Review this conversation range again.")
                }
                try request.validateRecall(of: original.text, state: state)
            }
        } else if let orderedMessagePicks,
           WorkspaceMessageOrder.grouped(request.selection?.workspaceSources ?? [], in: state.app) != orderedMessagePicks {
            throw StorageError("Workspace source changed. Search again.")
        }
        if mail {
            guard state.context.mail[request.taskID]?.active(request.taskID,in:state) == true else {
                throw StorageError("Private access expired. Select the source again.")
            }
        }
        if document != nil || !toolDocumentSources.isEmpty {
            let live = try state.liveDocument(request)
            func current(_ part: WorkingDocument.Fragment) -> String? {
                guard part.change == nil || live.active[part.source.reply]?.call == part.change else { return nil }
                return live.text(part)
            }
            let changed = StorageError("The conversation context changed. Review the available sources.")
            guard document == nil || live.revision == document?.revision,
                  document?.directory.map({ $0 == live.slots }) ?? true,
                  toolDocumentSources.values.allSatisfy({ $0.allSatisfy { current($0) != nil } })
            else { throw changed }
            if let document, !document.confirmations.isEmpty, document.confirmations != live.confirmations {
                throw changed
            }
            if let document, !document.fragments.isEmpty {
                // A valid locator alone does not authenticate a substituted
                // block. Rebind every retained byte range at dispatch.
                let blocks = Dictionary(grouping: input?.blocks ?? [], by: \.citation)
                for (key, part) in document.fragments {
                    guard let expected = current(part) else { throw changed }
                    if input != nil {
                        guard let matches = blocks[key], matches.count == 1, let block = matches.first,
                              block.kind == .progress, block.offers == nil,
                              block.text.utf8.elementsEqual(expected.utf8) else { throw changed }
                    }
                }
                if let prefix = document.prefix, input != nil {
                    guard let prior = blocks["reading-prefix"], prior.count == 1, let block = prior.first,
                          block.kind == .progress, block.offers == nil, DocumentFrame.digest(block.text) == prefix.digest
                    else { throw changed }
                }
            }
        }
        let needed = uses
        guard !needed.isEmpty else { return }
        // Only plain local dialogue can validate a suffix. A lookup,
        // selected item or derived reply can depend on earlier grants.
        let direct = local && request.selection == nil && request.queuedAfter == nil &&
            !deviceOperation && lookup.isEmpty && mandatory.isEmpty && replayParents == nil &&
            blocks.values.allSatisfy(\.isEmpty) &&
            history.keys.allSatisfy { id in
                guard let pair = localPairs[id], !inherited.contains(id) else { return false }
                return !pair.derived && pair.updatedUserText == nil
            }
        let access = try TurnAccess(request, state: state, registry: registry, local: local,
                                    validating: needed, validatingRecent: direct ? Set(history.keys) : nil)
        // Automatic model history has a narrower ceiling than explicit
        // lookup blocks, which revalidate against their own source grants.
        if !history.isEmpty, let live = access.history, live.recentSinceGap != nil,
           !Set(history.keys).isSubset(of: live.automaticRecent.map(\.id)) {
            throw StorageError("The earlier conversation changed. Review the sources and try again.")
        }
        if !decisionGroup.isEmpty {
            throw StorageError("The earlier conversation changed. Review the sources and try again.")
        }
        try access.validate(needed, verifyFiles: verifyFiles, in: state)
        if let replayParents {
            guard let history = access.history,
                  ChatHistory.LocalPair.links(Set(replayParents.keys), to: request.taskID,
                                              in: history.localPairs, cutoff: request.historyEnd) == replayParents else {
                throw StorageError("A previous exchange changed. Review the message and send it again.")
            }
        }
    }
}

private extension SourceUse {
    var usesHistory: Bool {
        switch self {
        case .history, .taskQuote, .recentChoice, .historyAvailable: true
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
         validating uses: Set<SourceUse>? = nil, validatingRecent: Set<UUID>? = nil,
         discover: Bool = true) throws {
        let gateway = OperationGateway(registry: registry)
        self.gateway = gateway
        expiry = .now + LookupLimits.callDuration
        guard let work = state.runs.first(where: { $0.id == request.taskID }),
              let chat = state.app.chats.first(where: { $0.id == work.chatID }) else {
            throw StorageError("The operation does not belong to this chat or model.")
        }
        guard request.basis?.selectionPolicy == AppState.currentInputPolicy else {
            throw StorageError("The source selection changed. Review the request and send it again.")
        }
        self.local = local
        lookupAllowed = request.basis?.blocksDiscovery != true && request.explicitLookup(local: local)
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
            return
        }
        guard let index = chat.messages.firstIndex(where: { $0.id == request.origin && $0.role == .user }) else {
            throw StorageError("Missing original message.")
        }
        priorAttachment = includeAttachments && request.basis?.blocksDiscovery != true ? chat.messages.prefix(index).last { $0.attachments?.isEmpty == false }?.id : nil
        if includeHistory {
            history = ChatHistory(state, chat: chat, before: index, work: work, local: local,
                                  validatingRecent: validatingRecent)
        } else {
            history = nil
        }
    }

    func validate(_ uses: Set<SourceUse>, verifyFiles: Bool, in state: ServerState? = nil) throws {
        let changed = StorageError("A source or its authorization changed. Review the selection and send a new message.")
        var verified = Set<UUID>()
        let index = state.flatMap { live -> CurrentChatPositions? in
            guard let id = scope.run, let pin = live.context.requests[id], CurrentChatPositions.applies(pin)
            else { return nil }
            return .init(live, chat: scope.chat, count: uses.count)
        }
        var workspaceRequest: ContextRequest?
        var messages = [UUID: Message]()
        if let history {
            for message in history.recent + history.earlier { messages[message.id] = message }
        }
        for use in uses {
            try Task.checkCancellation()
            switch use {
            case let .workspace(source):
                // Keep the server snapshot out of the access object. Validate
                // against its authoritative pin for this attempt, never the
                // locator's owner or a new grant acquired after admission.
                guard let state else { throw changed }
                if workspaceRequest == nil {
                    guard let id = scope.run, let pin = state.context.requests[id],
                          pin.basis?.target.provider.isLocal == local,
                          pin.sensitiveReply == nil, pin.handoffDigest == nil,
                          try gateway.policy.scope(for: pin, in: state) == scope else { throw changed }
                    workspaceRequest = pin
                }
                guard let pin = workspaceRequest else { throw changed }
                let positions = source.kind == .message && source.chat == scope.chat ? index : nil
                try CurrentChatPositions.$current.withValue(positions) {
                    try state.validateWorkspaceSource(source, for: pin)
                }
                if verifyFiles, source.kind == .document, verified.insert(source.id).inserted {
                    guard let reader = source.binding, let doc = state.documents?.first(where: {
                        $0.id == source.id && $0.version == source.version
                    }) else { throw changed }
                    try gateway.verifyWorkspaceCopy(doc, reader: reader, in: state)
                }
            case let .operation(location, revision):
                let entry = try catalog.operation(location)
                guard lookupAllowed, revision == nil || entry.revision == revision else { throw changed }
            case let .document(id, version, access):
                guard (access == .full ? fullDocuments.contains(id) : lookupAllowed) else { throw changed }
                _ = try catalog.resource(id, version: version)
                if verifyFiles, access != .directory, verified.insert(id).inserted {
                    try gateway.verify(use, in: self)
                }
            case let .skill(id, version, access):
                guard lookupAllowed || (selectedSkill == id && access == .entry) else { throw changed }
                let skill = try catalog.skill(id, version: version)
                switch access {
                case .directory: break
                case .entry:
                    if verifyFiles { try gateway.verify(use, in: self) }
                case .supplement(let name):
                    guard lookupAllowed, local, skill.supplementNames.contains(name) else { throw changed }
                    if verifyFiles { try gateway.verify(use, in: self) }
                }
            case let .note(id, version):
                guard catalog.notes.contains(where: { $0.id == id && $0.version == version }) else { throw changed }
            case let .recentChoice(id, revision, role, text):
                guard local, let message = history?.planningMessage(id, revision: revision),
                      message.role == role, message.text == text else { throw changed }
            case let .taskQuote(source, role, text, choice):
                guard local, let checked = history?.taskSource(source), checked.choice == choice,
                      checked.message.role == role, checked.message.text == text else { throw changed }
            case let .history(id, role, text):
                guard let message = messages[id], message.role == role, history?.replyText(message) == text
                else { throw changed }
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
