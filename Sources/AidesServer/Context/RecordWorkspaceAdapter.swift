import AidesCore
import Foundation

/// Host-only read path. Never invokes a component, replays a reply, reads a
/// rule's private output, or borrows an installation in the requesting Area.
struct RecordWorkspaceAdapter: WorkspaceSearchAdapter {
    let kinds: Set<WorkspaceSourceKind> = [.record, .rule, .run]

    private func key(_ kind: WorkspaceSourceKind, _ id: UUID) -> String {
        kind.rawValue + "/" + id.uuidString
    }

    private func rule(_ id: UUID, in state: ServerState) -> WorkspaceCandidate? {
        guard let raw = state.components.rules[id], let rule = try? state.automation(raw),
              rule.id == id, rule.workspace == state.workspaceID, rule.version > 0,
              let binding = try? state.activeBinding(rule.binding), binding.kind == .connector,
              binding.projects.isEmpty, binding.area == rule.area, binding.version == rule.bindingVersion,
              let projection = state.automationProjection(raw), let status = projection["status"]?.stringValue,
              status != "revoked", projection["name"] == .string(rule.name),
              AgentProjection.displayable(rule.name),
              !rule.name.hasPrefix("/"), !rule.name.lowercased().contains("file://") else { return nil }
        let level = CloudBoundary.classify(rule.name, inherited: binding.eligible ? .ordinary : .localOnly)
        guard level != .credential else { return nil }
        // automationProjection without a device deliberately excludes private
        // results. Allowlist again: schedule, input and targets are not summaries.
        let fields = WorkspaceSearchFields([status, "\(rule.spent)/\(rule.budget)"])
        let epoch = state.componentEpoch(binding)?.uuidString ?? ""
        guard let fingerprint = try? TaskBasis.fingerprint([rule.name, fields.canonical, rule.lock, epoch,
            String(rule.version), TaskBasis.fingerprint(binding)]) else { return nil }
        let source = WorkspaceSource(workspace: rule.workspace, area: binding.area, kind: .rule,
            id: id, version: rule.version, fingerprint: fingerprint, binding: binding.id,
            generation: binding.generation, localOnly: level != .ordinary)
        return WorkspaceCandidate(source: source, title: rule.name, fields: fields)
    }

    private func run(_ task: Run, chat: Chat, in state: ServerState) -> WorkspaceCandidate? {
        guard task.status.isTerminal, task.chatID == chat.id, chat.archivedAt == nil, task.handoffID == nil,
              state.context.traces[task.id]?.restricted != true,
              let scope = try? state.resolve(chat) else { return nil }
        if let prior = state.context.requests[task.id] {
            guard prior.taskID == task.id, prior.scope.workspaceID == scope.workspaceID, prior.sensitiveReply == nil,
                  prior.scope.path == scope.path, prior.origin == task.inputMessageID else { return nil }
        }
        // The public summary supplies a fixed title and safe failure text even
        // if the provider's original error contained credentials.
        let summary = task.summary()
        let fields = WorkspaceSearchFields([summary.status.rawValue, summary.error].compactMap { $0 })
        guard let fingerprint = try? TaskBasis.fingerprint([summary.title, fields.canonical, task.id.uuidString,
            chat.id.uuidString, scope.areaID?.uuidString ?? "", scope.projectID?.uuidString ?? "",
            TaskBasis.fingerprint(summary.updatedAt)]) else { return nil }
        let source = WorkspaceSource(workspace: scope.workspaceID, area: scope.areaID, project: scope.projectID,
            chat: chat.id, kind: .run, id: task.id, version: state.context.traces[task.id]?.completedAtRevision ?? 0,
            fingerprint: fingerprint, localOnly: true)
        return WorkspaceCandidate(source: source, title: summary.title, fields: fields)
    }

    private func summary(_ source: WorkspaceSource, in state: ServerState) -> WorkspaceCandidate? {
        switch source.kind {
        case .rule: return rule(source.id, in: state)
        case .run:
            let tasks = state.runs.filter { $0.id == source.id }
            let chats = state.app.chats.filter { $0.id == source.chat }
            guard tasks.count == 1, chats.count == 1 else { return nil }
            return run(tasks[0], chat: chats[0], in: state)
        default: return nil
        }
    }

    private func runs(in state: ServerState, visit: (WorkspaceCandidate) throws -> Void) throws {
        let chats = Dictionary(grouping: state.app.chats, by: \.id)
        var seen = Set<UUID>()
        let duplicate = Set(state.runs.compactMap { seen.insert($0.id).inserted ? nil : $0.id })
        for task in state.runs where task.status.isTerminal && !duplicate.contains(task.id) {
            try Task.checkCancellation()
            guard let matches = chats[task.chatID], matches.count == 1,
                  let item = run(task, chat: matches[0], in: state) else { continue }
            try visit(item)
        }
    }

    func freeze(in state: ServerState) throws -> [String: String] {
        var grants = [String: String]()
        for id in state.components.datasets.keys {
            try Task.checkCancellation()
            grants[key(.record, id)] = try? RecordDatasetSearch(id, in: state).stamp
        }
        for id in state.components.rules.keys {
            grants[key(.rule, id)] = rule(id, in: state)?.source.fingerprint
        }
        // Completed replies are append-only and host-stamped. Avoid storing
        // the full run history in every future task. Failed/cancelled and old
        // replies without a completion revision need their own commitments.
        grants["cutoff"] = String(state.app.revision)
        let chats = Dictionary(grouping: state.app.chats, by: \.id)
        for (id, matches) in chats where matches.count == 1 && matches[0].archivedAt == nil {
            guard let scope = try? state.resolve(matches[0]) else { continue }
            grants["chat/\(id)"] = try TaskBasis.fingerprint(scope.path)
        }
        for task in state.runs where task.status.isTerminal && state.context.traces[task.id]?.completedAtRevision == nil {
            guard let chat = chats[task.chatID]?.first else { continue }
            grants[key(.run, task.id)] = run(task, chat: chat, in: state)?.source.fingerprint
        }
        return grants
    }

    func allows(_ source: WorkspaceSource, frozen: [String: String], in state: ServerState) -> Bool {
        guard source.workspace == state.workspaceID else { return false }
        if source.kind == .run, source.version > 0 {
            guard let cutoff = frozen["cutoff"].flatMap(Int.init), source.version <= cutoff,
                  let chat = source.chat, let stamp = frozen["chat/\(chat)"] else { return false }
            let scope = ResolvedScope(workspaceID: source.workspace, areaID: source.area, projectID: source.project,
                                      chatID: chat, revision: 0)
            return stamp == (try? TaskBasis.fingerprint(scope.path))
        }
        guard let stamp = frozen[key(source.kind, source.id)] else { return false }
        if source.kind == .record {
            return stamp == (try? RecordDatasetSearch(source.id, in: state).stamp)
        }
        return stamp == source.fingerprint && summary(source, in: state)?.source == source.unsigned
    }

    func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates {
        try CloudBoundary.validate(query, local: access.local)
        let state = access.state
        var result = WorkspaceCandidates()
        guard access.scope.workspaceID == state.workspaceID, access.request == nil || access.frozen != nil,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return result }
        for (id, data) in state.components.datasets where access.includes(.record, area: data.area) {
            try Task.checkCancellation()
            guard let dataset = try? RecordDatasetSearch(id, in: state),
                  access.frozen == nil || access.frozen?[key(.record, id)] == dataset.stamp else { continue }
            let page = try dataset.search(query, local: access.local)
            result.hits += page.hits
            result.issues += page.issues
        }
        func add(_ candidate: WorkspaceCandidate) {
            let source = candidate.source
            guard access.includes(source.kind, area: source.area), access.local || !source.localOnly,
                  access.frozen.map({ allows(source, frozen: $0, in: state) }) ?? true,
                  candidate.title.localizedCaseInsensitiveContains(query) ||
                    candidate.excerpt.localizedCaseInsensitiveContains(query) else { return }
            result.hits.append(candidate)
        }
        if access.kind == nil || access.kind == .rule {
            for id in state.components.rules.keys {
                try Task.checkCancellation()
                if let candidate = rule(id, in: state) { add(candidate) }
            }
        }
        if access.local && (access.kind == nil || access.kind == .run) { try runs(in: state, visit: add) }
        return result
    }

    private func resolve(_ source: WorkspaceSource, in state: ServerState, forPage: Bool = false) throws -> String {
        if source.kind == .record {
            return try RecordDatasetSearch(source.id, in: state).resolve(source).body
        }
        guard let found = summary(source, in: state), found.source == source.unsigned else {
            throw RecordDatasetSearch.stale
        }
        return try found.preview(forPage: forPage)
    }

    func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String {
        guard access.scope.workspaceID == source.workspace, access.includes(source.kind, area: source.area),
              access.local || !source.localOnly, access.request == nil || access.frozen != nil else {
            throw RecordDatasetSearch.stale
        }
        if let frozen = access.frozen, !allows(source, frozen: frozen, in: access.state) {
            throw RecordDatasetSearch.stale
        }
        return try resolve(source, in: access.state, forPage: access.request == nil)
    }

    func validate(_ source: WorkspaceSource, in state: ServerState) throws {
        _ = try resolve(source, in: state)
    }

    /// Called after host signature verification. An aggregate or an unrelated
    /// events collection can never become a calendar update through this path.
    static func calendarEvent(_ source: WorkspaceSource, in state: ServerState) throws -> CJ {
        guard source.kind == .record,
              let event = try RecordDatasetSearch(source.id, in: state).resolve(source).event else {
            throw RecordDatasetSearch.stale
        }
        return event
    }
}
