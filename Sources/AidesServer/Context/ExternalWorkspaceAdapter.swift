import AidesCore
import Foundation

struct ExternalWorkspaceAdapter: WorkspaceSearchAdapter {
    let kinds: Set<WorkspaceSourceKind> = [.external]
    #if DEBUG
    @TaskLocal static var testService: (@Sendable (HostRequest) async throws -> CJ)?
    #endif

    func freeze(in state: ServerState) throws -> [String: String] {
        var frozen = [String:String]()
        for binding in state.bindings ?? [] where ExternalWorkspaceGrant.supported(binding, in: state) != nil {
            try Task.checkCancellation()
            frozen[binding.id.uuidString] = try? ExternalWorkspaceGrant(binding.id, in: state).stamp
        }
        return frozen
    }

    func allows(_ source: WorkspaceSource, frozen: [String:String], in state: ServerState) -> Bool {
        guard let grant = try? resolve(source, in: state) else { return false }
        return frozen[grant.binding.id.uuidString] == grant.stamp
    }

    func validate(_ source: WorkspaceSource, in state: ServerState) throws {
        _ = try resolve(source, in: state)
    }

    private func resolve(_ source: WorkspaceSource, in state: ServerState) throws -> ExternalWorkspaceGrant {
        guard let id = source.binding, let grant = try? ExternalWorkspaceGrant(id, in: state),
              source.kind == .external, source.workspace == grant.workspace,
              source.generation == grant.binding.generation, source.area == grant.binding.area,
              source.project == grant.page.projects.first, source.chat == nil,
              source.device == grant.device, source.account == grant.account,
              source.localOnly || grant.canForward,
              grant.resources.contains(where: { resource in
                  (try? grant.position(resource, unread: Self.isMail(source))) == source.position
              }) else { throw StorageError("External source changed. Search again.") }
        return grant
    }

    /// A signed reference can address an unread message. It cannot itself
    /// authorize the change or be submitted as a provider pin.
    static func isMail(_ source: WorkspaceSource) -> Bool {
        source.kind == .external && source.account != nil && source.localOnly &&
            source.position.hasPrefix("unread/")
    }

    static func matchingMail(_ source: WorkspaceSource, request: ContextRequest, in state: ServerState) throws -> CJ {
        try state.validateWorkspaceSource(source)
        let grant = try Self().resolve(source, in: state)
        guard isMail(source), request.handoffDigest != nil,
              let record = state.handoff(forTargetTask: request.taskID), record.proposal.source == source,
              request.scope.areaID == source.area, request.scope.projectID == source.project,
              let turn = state.context.mail[request.taskID], turn.binding == source.binding,
              turn.active(request.taskID, in: state) else { throw ComponentAdapterError.denied }
        var matches = [CJ]()
        for result in turn.evidence.values {
            for row in result["items"]?.list ?? [] {
                let stamp = try turn.workspaceMail.stamp(row)
                let identity = try grant.identity(object: stamp.object, revision: stamp.revision, resource: nil)
                if source.id == identity.id, source.version == identity.version, source.fingerprint == identity.digest {
                    matches.append(row)
                }
            }
        }
        guard matches.count == 1 else { throw ComponentAdapterError.conflict }
        return matches[0]
    }

    func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates {
        var result = WorkspaceCandidates()
        var budget = 16
        for binding in access.state.bindings ?? [] {
            try Task.checkCancellation()
            guard access.includes(.external, area: binding.area),
                  let profile = ExternalWorkspaceGrant.supported(binding, in: access.state),
                  !access.handoff || profile.mail else { continue }
            func issue(_ reason: WorkspaceSearchIssue.Reason) {
                result.issues.append(.init(kind: .external, reason: reason, area: binding.area))
            }
            guard let grant = try? ExternalWorkspaceGrant(binding.id, in: access.state),
                  (try? grant.check(access, in: access.state)) != nil else {
                issue(.unauthorized)
                continue
            }
            for resource in grant.resources {
                guard budget > 0 else { issue(.partial); break }
                budget -= 1
                do {
                    let (page, index) = try await grant.list(resource, access: access)
                    if let reason = Self.issue(page) {
                        issue(reason)
                        if reason != .partial { continue }
                    }
                    guard let rows = page["items"]?.arrayValue else { issue(.unavailable); continue }
                    for row in rows {
                        try Task.checkCancellation()
                        if access.handoff, row["unread"] == .bool(false) { continue }
                        guard let hit = try? grant.project(row, index: index, resource: resource) else {
                            issue(.partial)
                            continue
                        }
                        guard access.local || !hit.source.localOnly else { issue(.unauthorized); continue }
                        if hit.title.localizedCaseInsensitiveContains(query) ||
                            (!access.handoff && hit.excerpt.localizedCaseInsensitiveContains(query)) {
                            result.hits.append(hit)
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { issue(Self.failure(error)) }
            }
        }
        return result
    }

    func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String {
        let grant = try resolve(source, in: access.state)
        guard !access.handoff, access.local || !source.localOnly else { throw ComponentAdapterError.denied }
        for resource in grant.resources {
            guard try grant.position(resource, unread: Self.isMail(source)) == source.position else { continue }
            let (page, index) = try await grant.list(resource, access: access)
            guard Self.issue(page) == nil || Self.issue(page) == .partial else { throw ComponentAdapterError.unavailable }
            let rows = (page["items"]?.list ?? []).compactMap {
                try? grant.project($0, index: index, resource: resource)
            }.filter { $0.source.id == source.id }
            guard rows.count == 1, let hit = rows.first, hit.source == source.unsigned else { break }
            return [hit.title, hit.excerpt].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        throw StorageError("The external item changed. Search again.")
    }

    static func issue(_ page: CJ) -> WorkspaceSearchIssue.Reason? {
        switch page["status"]?.stringValue {
        case nil, "ok", "empty": page["next"] == nil ? nil : .partial
        case "partial": .partial
        case "offline": .offline
        case "restricted", "unauthorized", "revoked": .unauthorized
        case "unsupported": .unsupported
        default: .unavailable
        }
    }

    static func failure(_ error: Error) -> WorkspaceSearchIssue.Reason {
        switch error {
        case AppleFailure.offline, ServiceTransportError.connection: .offline
        case AppleFailure.unauthorized, AppleFailure.revoked, AppleFailure.locked,
             ComponentAdapterError.denied, is OperationGateway.Denied: .unauthorized
        case AppleFailure.unsupported: .unsupported
        default: .unavailable
        }
    }
}

extension ExternalWorkspaceGrant {
    var canForward: Bool {
        profile.apple && binding.eligible && settings["apple"]?["cloud"] == .bool(true)
    }

    func position(_ resource: String?, unread: Bool) throws -> String {
        let transferable = profile.mail && profile != .gmail && unread
        return (transferable ? "unread/" : "list/") + stamp + "/" + (try TaskBasis.fingerprint(resource))
    }

    func identity(object: String, revision: String, resource: String?) throws -> (id: UUID, version: Int, digest: String) {
        let locator = try TaskBasis.fingerprint([workspace.uuidString, binding.id.uuidString,
            account?.uuidString ?? "", device.uuidString, profile.rawValue, resource ?? "", object])
        let digest = try TaskBasis.fingerprint([stamp, locator, revision])
        guard let version = Int(digest.prefix(15), radix: 16) else { throw ComponentAdapterError.invalid }
        return (try OperationGateway.operationID(locator), version, digest)
    }

    /// Do not copy raw service objects, paths, remote IDs, selectors, or
    /// continuation tokens into messages, locators, checkpoints or previews.
    func project(_ row: CJ, index: WorkspaceMailIndex, resource: String?) throws -> WorkspaceCandidate {
        let object: String, revision: String, title: String, fields: [String]
        if profile.mail {
            let item = try index.stamp(row)
            object = item.object
            revision = item.revision
            title = try row.field("subject")
            fields = ["sender", "date"]
        } else if profile == .webdav {
            object = try row.field("path")
            title = try row.field("name")
            revision = try row.field("etag")
            fields = ["kind", "modified"]
        } else {
            object = try row.field("id")
            title = try row.field("title")
            revision = try row.field(profile.apple ? "revision" : "version")
            switch profile {
            case .calendar: fields = ["start", "end", "timeZone", "location"]
            case .reminders: fields = ["status", "date", "time", "zone"]
            default: fields = ["type", "modified"]
            }
        }
        guard !object.isEmpty, !revision.isEmpty, !title.isEmpty else { throw ComponentAdapterError.invalid }
        let details = fields.compactMap { row[$0]?.stringValue }.filter { !$0.isEmpty }
        let excerpt = details.joined(separator: " · ")
        var level: CloudBoundary.Level = canForward ? .ordinary : .localOnly
        for (key, field) in row.objectValue ?? [:] {
            // Authenticated transport pins are never content or displayed.
            guard !["id","version","revision","thread","etag"].contains(key),
                  let value = field.stringValue else { continue }
            level = CloudBoundary.classify(value, field: key, inherited: level)
        }
        guard level != .credential, [title, excerpt].allSatisfy({
            !$0.hasPrefix("/") && !$0.hasPrefix("~/") && !$0.localizedCaseInsensitiveContains("file://") &&
            !$0.contains("/Users/") && !$0.contains("/private/") && !$0.contains("\n")
        }) else { throw ComponentAdapterError.denied }
        let key = try identity(object: object, revision: revision, resource: resource)
        let digest = profile.mail ? key.digest : try TaskBasis.fingerprint([key.digest, title, excerpt])
        let source = WorkspaceSource(workspace: workspace, area: binding.area, project: page.projects.first,
            kind: .external, id: key.id, version: key.version,
            position: try position(resource, unread: row["unread"] == .bool(true)), fingerprint: digest,
            binding: binding.id, generation: binding.generation, account: account, device: device,
            localOnly: level != .ordinary)
        return WorkspaceCandidate(source: source, title: title, excerpt: excerpt)
    }
}
