import AidesCore
import Foundation
import Vapor

/// Resolve both kinds of principal before entering any adapter. Persisted
/// conversations always win over draft metadata, including project ownership.
private struct WorkspaceReader {
    let subject: OperationScope
    let scope: ResolvedScope
    let device: UUID
    let request: ContextRequest?
    let persisted: Bool

    var local: Bool { request?.basis?.target.provider.isLocal ?? true }

    init(_ caller: WorkspaceCaller, policy: Policy, in state: ServerState) throws {
        switch caller {
        case let .page(device, draft):
            var subject = try policy.page(device, in: state)
            let stored = state.app.chats.first { $0.id == draft.id }
            let chat = stored ?? Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
            let scope = try state.resolve(chat)
            guard chat.archivedAt == nil, try Self.matches(draft, scope: scope, in: state) else {
                throw Abort(.conflict, reason: "Conversation changed. Search again.")
            }
            subject.area = scope.areaID
            subject.project = scope.projectID
            subject.chat = scope.chatID
            self.subject = subject
            self.scope = scope
            self.device = device
            request = nil
            persisted = stored != nil
        case let .run(request):
            subject = try policy.scope(for: request, in: state)
            guard request.basis?.workspaceRead != nil,
                  let pin = state.context.requests[request.taskID] else { throw OperationGateway.Denied() }
            // Use the server copy, never an attempted replacement of a field
            // not needed by the ordinary operation policy.
            self.request = pin
            scope = pin.scope
            device = pin.deviceID
            persisted = true
        }
        try state.requireWorkspaceOwner(area: scope.areaID, project: scope.projectID, chat: persisted ? scope.chatID : nil)
        guard state.workspaceSourceKey?.count == 32 else { throw Abort(.conflict) }
    }

    static func matches(_ draft: OptionsRequest, scope: ResolvedScope, in state: ServerState) throws -> Bool {
        let area = try state.chatArea(draft.area, projectID: draft.project)
        return draft.id == scope.chatID && draft.project == scope.projectID && area == scope.areaID
    }

    func check(_ source: WorkspaceSource, in state: ServerState) throws {
        if let request {
            try state.validateWorkspaceSource(source, for: request)
        } else {
            try state.validateWorkspaceSource(source, in: scope.chatID, device: device)
        }
    }

    func access(_ adapter: any WorkspaceSearchAdapter, in state: ServerState, gateway: OperationGateway,
                host: Host?, store: StateStore<ServerState>?, area: UUID?,
                kind: WorkspaceSourceKind?) throws -> WorkspaceReadAccess {
        let frozen = request?.basis?.workspaceRead?.frozen(for: adapter)
        guard request == nil || frozen != nil else { throw OperationGateway.Denied() }
        return WorkspaceReadAccess(state: state, gateway: gateway, host: host, store: store,
                                   scope: scope, device: device, request: request, local: local,
                                   area: area, kind: kind, frozen: frozen)
    }

    func recheck(_ caller: WorkspaceCaller, gateway: OperationGateway, in state: ServerState) throws {
        let current = try Self(caller, policy: gateway.policy, in: state)
        guard current.subject == subject, current.persisted == persisted, current.scope.path == scope.path else {
            throw Abort(.conflict, reason: "Conversation changed. Search again.")
        }
    }
}

extension OperationGateway {
    func searchWorkspace(_ search: WorkspaceSearchRequest, caller: WorkspaceCaller, in state: ServerState,
                         host: Host? = nil, store: StateStore<ServerState>? = nil,
                         research: HomeResearchReader? = nil, conversationPairs: Bool = false) async throws -> WorkspaceSearchPage {
        let reader = try WorkspaceReader(caller, policy: policy, in: state)
        if conversationPairs {
            guard research == nil, search.kind == .message,
                  let pin = reader.request, pin.permitsContinuedPlanning, pin.permitsWorkspaceDiscovery,
                  !pin.steering.noLookup, pin.basis?.recall?.excludesHistory != true,
                  pin.basis?.workspaceRead?.hasSearchTargets == true else { throw Denied() }
        }
        if let research {
            guard reader.request == nil, reader.device == research.device, search.kind == .message,
                  reader.scope.chatID == research.draft.id else { throw Denied() }
        }
        let query = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reader.request?.basis?.blocksDiscovery != true, search.workspace == reader.subject.workspace,
              try WorkspaceReader.matches(search.draft, scope: reader.scope, in: state),
              reader.local || reader.request?.permitsWorkspaceDiscovery == true else { throw Abort(.forbidden) }
        guard !query.isEmpty, search.query.utf8.count <= 512, (1...40).contains(search.limit),
              (search.cursor?.utf8.count ?? 0) <= 96 else { throw Abort(.badRequest) }
        try state.requireWorkspaceOwner(area: search.area, project: nil, chat: nil)
        let level = CloudBoundary.classify(query)
        guard level != .credential, reader.local || level == .ordinary else {
            throw Abort(.forbidden, reason: "The query contains restricted material.")
        }
        var results = WorkspaceCandidates()
        let file = reader.request?.basis?.workspaceRead?.fileLocation
        if let file {
            guard reader.local, search.kind == nil || search.kind == .file,
                  search.area == nil || search.area == file.area else { throw Denied() }
        }
        for adapter in WorkspaceAdapters.all {
            if file != nil && !(adapter is DocumentWorkspaceAdapter) { continue }
            if let kind = search.kind, !adapter.kinds.contains(kind) { continue }
            // A broad search may still have legitimate non-history targets.
            if reader.request?.basis?.recall?.excludesHistory == true,
               adapter.kinds.contains(.message) || adapter.kinds.contains(.memory) { continue }
            try Task.checkCancellation()
            let current = await store?.snapshot() ?? state
            try reader.recheck(caller, gateway: self, in: current)
            try current.requireWorkspaceOwner(area: search.area, project: nil, chat: nil)
            var access = try reader.access(adapter, in: current, gateway: self, host: host, store: store,
                                           area: file?.area ?? search.area, kind: file == nil ? search.kind : .file)
            access.research = research
            access.conversationPairs = conversationPairs
            do {
                // A local query may itself be private. It cannot be forwarded
                // to a third party as a search string.
                if adapter.kinds.contains(.external), level != .ordinary {
                    results.issues.append(.init(kind: .external, reason: .unauthorized, area: search.area))
                    continue
                }
                let batch = try await adapter.search(query, access: access)
                results.hits += batch.hits.filter {
                    adapter.kinds.contains($0.source.kind) && access.includes($0.source.kind, area: $0.source.area)
                }
                results.issues += batch.issues.filter {
                    adapter.kinds.contains($0.kind) && access.includes($0.kind, area: $0.area ?? search.area)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Never pass adapter diagnostics (which may contain service
                // responses, paths or user input) to the client or the model.
                for kind in adapter.kinds where search.kind == nil || search.kind == kind {
                    results.issues.append(.init(kind: kind, reason: .unavailable, area: search.area))
                }
            }
        }
        let latest = await store?.snapshot() ?? state
        try reader.recheck(caller, gateway: self, in: latest)
        try latest.requireWorkspaceOwner(area: search.area, project: nil, chat: nil)
        return try observed("search_workspace", scope: reader.subject, key: search.kind?.rawValue ?? "all") {
            try WorkspaceResults.page(results, for: search, reader: reader, in: latest, pairs: conversationPairs,
                                      research: research != nil)
        }
    }

    func readWorkspace(_ source: WorkspaceSource, caller: WorkspaceCaller, in state: ServerState,
                       host: Host? = nil, store: StateStore<ServerState>? = nil) async throws -> String {
        let reader = try WorkspaceReader(caller, policy: policy, in: state)
        let current = await store?.snapshot() ?? state
        try reader.recheck(caller, gateway: self, in: current)
        try reader.check(source, in: current)
        let adapter = try WorkspaceAdapters.adapter(for: source)
        let access = try reader.access(adapter, in: current, gateway: self, host: host, store: store,
                                       area: source.area, kind: source.kind)
        let text = try await adapter.read(source, access: access)
        let latest = await store?.snapshot() ?? state
        return try observed("read_workspace", scope: reader.subject, target: source.id, key: String(source.version)) {
            try reader.recheck(caller, gateway: self, in: latest)
            try reader.check(source, in: latest)
            guard text.utf8.count <= 1_048_576 else { throw StorageError("Narrow the search to a shorter passage.") }
            try CloudBoundary.validate(text, local: reader.local)
            return text
        }
    }
}

private enum WorkspaceResults {
    private struct Ranked {
        let priority: Int
        let score: Int
        let hit: WorkspaceSearchHit

        static func ordered(_ a: Self, _ b: Self) -> Bool {
            if a.priority != b.priority { return a.priority > b.priority }
            if a.score != b.score { return a.score > b.score }
            if a.hit.title != b.hit.title { return a.hit.title < b.hit.title }
            return a.hit.source.signature < b.hit.source.signature
        }
    }

    private static func priority(_ source: WorkspaceSource, in scope: ResolvedScope) -> Int {
        if source.chat == scope.chatID { return 3 }
        if let project = scope.projectID, source.project == project { return 2 }
        return source.area == scope.areaID ? 1 : 0
    }

    private static func prefix(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= bytes else { break }
            result.append(character)
        }
        return result
    }

    static func page(_ results: WorkspaceCandidates, for search: WorkspaceSearchRequest,
                     reader: WorkspaceReader, in state: ServerState, pairs: Bool, research: Bool) throws -> WorkspaceSearchPage {
        let auth = try WorkspaceSourceAuth(state)
        var visible = [WorkspaceSource: Ranked]()
        var originals: SavedMessageIndex?
        for candidate in results.hits {
            try Task.checkCancellation()
            let source = candidate.source
            guard source.signature.isEmpty, reader.local || !source.localOnly,
                  (try? state.validateWorkspaceOwner(source)) != nil else { continue }
            let adapter = try WorkspaceAdapters.adapter(for: source)
            if !research, reader.request?.homeResearch == nil, source.kind == .message,
               source.chat == reader.scope.chatID {
                if originals == nil, let chat = state.app.chats.first(where: { $0.id == reader.scope.chatID }) {
                    originals = SavedMessageIndex(in: chat, device: reader.device, state: state,
                                                  request: reader.request, cloud: !reader.local)
                }
                guard let originals,
                      (try? MemoryWorkspaceAdapter().validate(source, in: state, for: reader.request,
                                                              originals: originals)) != nil else { continue }
            } else if (try? adapter.validate(source, in: state)) == nil { continue }
            if let request = reader.request {
                guard let frozen = request.basis?.workspaceRead?.frozen(for: adapter),
                      adapter.allows(source, frozen: frozen, in: state) else { continue }
            }
            let excerpt = reader.request == nil ? candidate.pageExcerpt : candidate.excerpt
            var level = CloudBoundary.classify(candidate.title + "\n" + candidate.excerpt)
            if excerpt != candidate.excerpt {
                level = CloudBoundary.classify(candidate.title + "\n" + excerpt, inherited: level)
            }
            guard level != .credential, level == .ordinary || (reader.local && source.localOnly) else { continue }
            let hit = WorkspaceSearchHit(source: try auth.issue(source), title: prefix(candidate.title, bytes: 256),
                                         excerpt: prefix(excerpt, bytes: 1024))
            let rank = Ranked(priority: priority(source, in: reader.scope), score: candidate.score, hit: hit)
            if let prior = visible[source], !Ranked.ordered(rank, prior) { continue }
            visible[source] = rank
        }

        if pairs {
            // Both sides inherit the best matching score. A projected
            // excerpt can fail a check that the full message passed. Never
            // reveal its match via the other side, page counts or a cursor.
            let turns = Dictionary(grouping: visible.keys, by: \.fingerprint)
            for turn in turns.values {
                try Task.checkCancellation()
                guard turn.count == 2, turn[0].chat == turn[1].chat,
                      turn.contains(where: { $0.messageAuthor == .user }),
                      turn.contains(where: { $0.messageAuthor == .assistant }) else {
                    for source in turn { visible[source] = nil }
                    continue
                }
            }
        }

        // Authorization, field projection and content checks precede *all*
        // ordering, pagination and counts. A changed result set invalidates a
        // cursor instead of skipping or revealing rows after revocation.
        let ordered = visible.values.sorted { a, b in
            if pairs {
                let x = a.hit.source, y = b.hit.source
                if a.priority != b.priority { return a.priority > b.priority }
                if a.score != b.score { return a.score > b.score }
                if x.version != y.version { return x.version > y.version }
                if x.fingerprint != y.fingerprint { return x.fingerprint < y.fingerprint }
                if x.position != y.position { return x.position == MessageRole.user.rawValue }
            }
            return Ranked.ordered(a, b)
        }
        var first = 0
        var next: String?
        if search.cursor != nil || ordered.count > search.limit {
            let identity = [search.workspace.uuidString, reader.device.uuidString, reader.scope.chatID.uuidString,
                            reader.scope.areaID?.uuidString ?? "", reader.scope.projectID?.uuidString ?? "",
                            reader.subject.run?.uuidString ?? "", reader.subject.attempt?.uuidString ?? "",
                            search.area?.uuidString ?? "", search.kind?.rawValue ?? "", search.query, String(search.limit)]
            let digest = try TaskBasis.fingerprint(identity + (pairs ? ["pairs"] : []) + ordered.map { $0.hit.source.signature })
            if let cursor = search.cursor {
                guard let part = cursor.split(separator: ".").first, let offset = Int(part),
                      offset > 0, offset < ordered.count, cursor == auth.cursor(offset: offset, digest: digest)
                else { throw Abort(.conflict, reason: "Search results changed. Search again.") }
                first = offset
            }
            let end = first + search.limit
            if end < ordered.count { next = auth.cursor(offset: end, digest: digest) }
        }
        var seen = Set<WorkspaceSearchIssue>()
        let issues = results.issues.filter { seen.insert($0).inserted }
        let page = ordered.dropFirst(first).prefix(search.limit).map { ranked in
            var hit = ranked.hit
            // Offers are only for the interactive picker, never for model discovery.
            if reader.request == nil, hit.source.area != reader.scope.areaID,
               ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" {
                hit.areaChangeAction = state.areaChangeAction(for: hit.source)
            }
            return hit
        }
        return WorkspaceSearchPage(hits: page,
                                   nextCursor: next, issues: Array(issues.prefix(40)), total: ordered.count)
    }
}

/// Reject client-supplied principal, run, or delegation fields rather than
/// silently ignoring them. Invalid workspace previews cannot fall back to the
/// unversioned legacy draft shape.
@discardableResult
func checkWorkspaceFields(_ request: Request, allowed: Set<String>) throws -> Set<String> {
    guard let bytes = request.body.data, bytes.readableBytes <= 32_768,
          let object = try? JSONSerialization.jsonObject(with: Data(bytes.readableBytesView)) as? [String: Any],
          Set(object.keys).isSubset(of: allowed) else { throw Abort(.badRequest) }
    return Set(object.keys)
}

#if DEBUG
extension OperationGateway {
    // Only the signed message adapter, never the page principal.
    func probeMessageAccess(_ request: ContextRequest, state: ServerState) throws -> WorkspaceReadAccess {
        let reader = try WorkspaceReader(.run(request), policy: policy, in: state)
        guard !reader.local, reader.request?.selection?.lookup == true,
              reader.request?.basis?.blocksDiscovery == false else { throw Denied() }
        return try reader.access(MemoryWorkspaceAdapter(), in: state, gateway: self,
                                 host: nil, store: nil, area: nil, kind: .message)
    }
}
#endif

extension OperationGateway {
    func browsingAccess(_ request: ContextRequest, state: ServerState) throws -> WorkspaceReadAccess {
        let reader = try WorkspaceReader(.run(request), policy: policy, in: state)
        guard !reader.local, reader.request?.selection?.permitsChatBrowse == true,
              reader.request?.basis?.blocksDiscovery == false else { throw Denied() }
        return try reader.access(MemoryWorkspaceAdapter(), in: state, gateway: self,
                                 host: nil, store: nil, area: nil, kind: .message)
    }
}

extension OperationGateway {
    /// One immutable snapshot for the workspace read, bracketed by full
    /// frame checks in ChatReader.read. Never use a cached body as authority.
    func readCurrentChat(_ batch: ChatReader.CheckedBatch, positions: [Int],
                         deadline: ContinuousClock.Instant) async throws -> [Int: ChatReading.Text] {
        let state = batch.state, window = batch.window, pin = window.request
        guard CurrentChatPositions.applies(pin), let grant = pin.selection?.chatBrowse,
              grant.id == window.approval.id, !window.hasGaps, grant.chats[0].turns == window.pairs.count,
              let run = state.runs.firstIndex(where: { $0.id == pin.taskID && $0.status == .running }),
              !positions.isEmpty, positions.count <= window.pairs.count, Set(positions).count == positions.count,
              positions.allSatisfy({ (1...window.pairs.count).contains($0) }) else { throw Denied() }
        let caller = WorkspaceCaller.run(pin)
        let reader = try WorkspaceReader(caller, policy: policy, in: state)
        try reader.recheck(caller, gateway: self, in: state)
        guard !reader.local, reader.persisted, reader.device == pin.deviceID,
              reader.scope.chatID == window.approval.offer.chat else { throw Denied() }
        let adapter = MemoryWorkspaceAdapter()
        let access = try reader.access(adapter, in: state, gateway: self, host: nil, store: nil,
                                       area: reader.scope.areaID, kind: .message)
        let index = CurrentChatPositions(state, chat: reader.scope.chatID, count: positions.count * 2, request: pin)
        // Check liveness at each side without reconstructing all 2048
        // original digests for every individual message. The caller resolves
        // the entire current grant again before accepting any of this batch.
        func checkpoint() async throws -> ServerState {
            try Task.checkCancellation()
            let live = await batch.store.snapshot()
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ChatReadAccess.Failure.exhausted }
            guard live.workspaceID == state.workspaceID, live.app.revision == state.app.revision,
                  live.contextRevision == state.contextRevision, live.workspaceSourceKey == state.workspaceSourceKey,
                  live.runs.indices.contains(run), live.runs[run].id == pin.taskID, live.runs[run].status == .running,
                  let current = live.context.requests[pin.taskID], current.attemptID == window.approval.offer.attempt,
                  current.needsNewApproval != true, current.basisVersion == 13, current.scope == pin.scope,
                  current.taskID == pin.taskID, current.origin == pin.origin, current.cutoff == pin.cutoff,
                  current.steering.sequence == 0, !current.steering.noLookup,
                  current.selection?.permitsChatBrowse == true, current.reviewModelID == pin.reviewModelID,
                  live.app.settings.reviewModelID == pin.reviewModelID, window.approval.offer.route.available(in: live.app),
                  current.deviceID == pin.deviceID, current.modelID == pin.modelID,
                  current.connectionID == pin.connectionID, current.credentialRevision == pin.credentialRevision,
                  current.selection?.chatBrowse == grant, grant.offer == live.agentToolOffer(for: pin.deviceID)
            else { throw ChatReadAccess.Failure.changed }
            try live.requirePairedDevice(reader.device)
            return live
        }
        func original(_ source: WorkspaceSource) async throws -> String {
            #if DEBUG
            try await ChatReader.beforeReadingSide?(source.id)
            #endif
            let live = try await checkpoint()
            guard source.kind == .message, source.chat == reader.scope.chatID, source.area == reader.scope.areaID,
                  source.project == reader.scope.projectID, !source.localOnly,
                  live.disabledMemory?.isDisjoint(with: reader.scope.path) != false,
                  reader.scope.path.allSatisfy({ live.automaticEpochs?[$0] == state.automaticEpochs?[$0] })
            else { throw Denied() }
            let text = try await CurrentChatPositions.$current.withValue(index) {
                try reader.check(source, in: state)
                return try await adapter.read(source, access: access)
            }
            // Operation callbacks must not inherit the immutable read pass.
            let body = try observed("read_workspace", scope: reader.subject, target: source.id, key: String(source.version)) {
                try CurrentChatPositions.$current.withValue(index) {
                    try reader.check(source, in: state)
                }
                guard text.utf8.count <= ReviewedInterval.messageBytes else { throw Denied() }
                try CloudBoundary.validate(text, local: reader.local)
                return text
            }
            _ = try await checkpoint()
            return body
        }
        var pages = [Int: ChatReading.Text]()
        for n in positions {
            let pair = window.pairs[n-1]
            let user = try await original(pair.user)
            let assistant = try await original(pair.assistant)
            pages[n] = .init(user: user, assistant: assistant)
        }
        let latest = try await checkpoint()
        try reader.recheck(caller, gateway: self, in: latest)
        return pages
    }
}
