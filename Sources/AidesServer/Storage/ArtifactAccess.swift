import AidesCore
import Foundation

private extension ArtifactRecord {
    // The host issues CSV, Markdown reports and charts only for explicitly selected
    // workspace documents and non-private workspace storage operations.
    func permitsTableUse(_ purpose: ArtifactPurpose, pinnedRows: Bool) -> Bool {
        guard format == .csv || format == .markdown || format == .chart else { return false }
        switch purpose {
        case .display, .copy, .export, .saveAs: return true
        case .cite: return pinnedRows && format == .csv
        case .run, .edit, .model: return false
        }
    }
}

extension ServerState {
    func canDisplayArtifact(_ ref: ArtifactRef, chatID: UUID, messageID: UUID, deviceID: UUID) -> Bool {
        guard let workspaceID, let chat = app.chats.first(where: { $0.id == chatID }),
              let scope = try? resolve(chat) else { return false }
        let access = ArtifactAccess(workspaceID: workspaceID, areaID: scope.areaID, chatID: chatID,
                                    messageID: messageID, reference: ref, purpose: .display)
        return (try? requireArtifact(access, deviceID: deviceID)) != nil
    }

    /// Shared with projection and run-time consumers. The locator alone cannot
    /// select an object, even if a caller knows an ID and a valid checksum.
    func requireArtifact(_ access: ArtifactAccess, deviceID: UUID) throws -> ArtifactRecord {
        try requirePairedDevice(deviceID)
        guard ChatProjection.available, workspaceID == access.workspaceID, context.mail[access.messageID] == nil,
              let chat = app.chats.first(where: { $0.id == access.chatID }) else {
            throw ArtifactFileError.unavailable
        }
        let scope = try resolve(chat)
        let matches = artifacts.values.lazy.filter { $0.ref == access.reference }.prefix(2)
        guard let record = matches.first, matches.count == 1,
              record.workspaceID == access.workspaceID, record.areaID == scope.areaID,
              record.projectID == scope.projectID, record.chatID == chat.id,
              record.areaID == access.areaID, artifacts[record.blobID] == record,
              (1...record.format.maximumBytes).contains(record.byteCount) else { throw ArtifactFileError.unavailable }
        try record.checkLifetime()

        if record.reportReceipt != nil {
            _ = try requireWeeklyReport(access, record: record, deviceID: deviceID)
            return record
        }
        guard let viewer = access.owningMessage(in: app) else { throw ArtifactFileError.unavailable }
        if case .snapshot = record.source {
            guard ownsSnapshot(record, in: chat, viewer: viewer) else { throw ArtifactFileError.unavailable }
        } else {
            guard viewer.role == .assistant, record.messageID == access.messageID else { throw ArtifactFileError.unavailable }
        }
        // Only a host-issued source table may attach selected rows to a
        // draft. Recheck the exact attempt and trace, even if some other
        // passage of the same document remains accessible.
        let owners = viewer.presentation?.blocks.filter { $0.artifact == access.reference } ?? []
        let pinnedRows = owners.contains { $0.kind == "table" }
        if pinnedRows {
            guard owners.count == 1, let block = owners.first, record.format == .csv,
                  block.payload?["sha256"] == .string(record.sha256),
                  block.payload?["key"]?.stringValue != nil, block.id.hasPrefix("src1:"),
                  canDisplayReplySource(block, chat: chat.id, task: viewer.id, device: deviceID)
            else { throw ArtifactFileError.unavailable }
        }
        switch record.source {
        case .snapshot:
            guard [.display, .saveAs, .copy, .export].contains(access.purpose) else { throw ArtifactFileError.unavailable }
        case .generated:
            switch access.purpose {
            case .run, .edit:
                guard record.format == .canvas, chat.archivedAt == nil else { throw ArtifactFileError.unavailable }
            case .model:
                // External routing requires a fresh, destination-specific model
                // decision. The download service never grants model access.
                throw ArtifactFileError.unavailable
            case .display, .copy, .cite, .export, .saveAs: break
            }
        case .component(let installation, let binding, let operation):
            guard record.permitsTableUse(access.purpose, pinnedRows: pinnedRows),
                  context.requests[record.messageID]?.scope.chatID == chat.id,
                  canDisplayComponentArtifact(installationID: installation, bindingID: binding,
                                              operationID: operation, task: record.messageID, device: deviceID)
            else { throw ArtifactFileError.unavailable }
        case .document(let document, let version):
            let permitted = record.format == .canvas
                ? allowsCanvasArtifact(record, purpose: access.purpose, device: deviceID)
                : record.permitsTableUse(access.purpose, pinnedRows: pinnedRows)
            guard permitted,
                  context.requests[record.messageID]?.scope.chatID == chat.id,
                  canDisplayDocumentArtifact(documentID: document, version: version, task: record.messageID,
                                             device: deviceID) else { throw ArtifactFileError.unavailable }
        case .operation(let operation):
            guard access.purpose == .display,
                  let pin = context.requests[record.messageID], pin.scope.chatID == chat.id,
                  pin.projectWork?.operations.contains(where: { $0.id == operation }) == true,
                  runs.contains(where: { $0.id == record.messageID && $0.chatID == chat.id && $0.status == .completed })
            else { throw ArtifactFileError.unavailable }
            _ = try Policy().current(pin, in: self)
        }
        return record
    }

    /// A connector may expire while the current view is open and no sync
    /// events are being sent. The client needs the earlier of both deadlines.
    func artifactDeadline(_ record: ArtifactRecord) -> Date? {
        func expiry(_ id: UUID) -> Date? {
            guard let field = components.settings[id]?["expires"] else { return nil }
            guard let limit = field.intValue else { return .distantPast }
            return Date(timeIntervalSince1970: Double(limit))
        }
        let source: Date?
        switch record.source {
        case .component(_, let binding, _):
            source = expiry(binding)
        case .document(let document, let version):
            let pin = context.requests[record.messageID]
            if let choice = pin?.selection?.scopedCanvasSummary ?? pin?.selection?.reportCanvas,
               choice.documentID == document, choice.version == version {
                source = expiry(choice.bindingID)
            } else {
                guard let basis = pin?.basis else { return .distantPast }
                source = bindings?.compactMap { binding -> Date? in
                    guard binding.area == record.areaID, binding.kind == .connector,
                          let deadline = expiry(binding.id), deadline > .now,
                          basis.bindings[binding.id.uuidString] != nil,
                          contextDocuments(binding, local: basis.target.provider.isLocal).contains(where: {
                              $0.id == document && $0.version == version
                          }) else { return nil }
                    return deadline
                }.min()
            }
        case .generated, .snapshot, .operation: source = nil
        }
        return [source, record.expiresAt].compactMap { $0 }.min()
    }

    /// Workspace-owned results and explicitly kept copies outlive their originating device.
    /// Keep archived references while cutting off their active use.
    private func retainsArtifactSource(_ record: ArtifactRecord) -> Bool {
        guard record.source != .generated else { return true }
        if case .snapshot = record.source { return true }
        guard let pin = context.requests[record.messageID], pin.scope.chatID == record.chatID,
              pin.scope.areaID == record.areaID, pin.scope.projectID == record.projectID,
              app.devices.contains(where: { $0.id == pin.deviceID }) else { return false }
        switch record.source {
        case .generated, .snapshot: return true
        case .component(let installation, let binding, _):
            guard let current = try? activeBinding(binding), let package = installed?[current.component],
                  package.installation == installation, let basis = pin.basis else { return false }
            return basis.epoch(for: current) == componentEpoch(current) &&
                context.traces[record.messageID]?.sources.contains {
                    $0.location.id == binding && $0.location.version == current.version
                } == true
        case .document(let document, let version):
            if record.format == .canvas { return hasCanvasSource(record) }
            guard let source = documents?.first(where: { $0.id == document && $0.version == version }),
                  let basis = pin.basis, basis.allows(source), let area = record.areaID else { return false }
            return bindings?.contains {
                $0.area == area && $0.kind == .connector && $0.enabled && componentsAllowed($0) &&
                basis.epoch(for: $0) == componentEpoch($0) && bindingInTime($0.id) && basis.bindings[$0.id.uuidString] != nil &&
                documentReader(source, requested: $0.id, permission: "reference") != nil
            } == true
        case .operation:
            return pin.projectWork?.intent.binding == record.projectID.flatMap { checkFolders?[$0]?.binding.id }
                && pin.projectWork != nil
        }
    }

    fileprivate var needsArtifactPruning: Bool {
        artifacts.values.contains {
            ($0.expiresAt.map { $0 <= .now } ?? false) || !retainsArtifactSource($0)
        }
    }

    /// Runs only inside the workspace commit. Losing a network lease, closing
    /// a window or archiving a chat does not delete a user's independent work.
    mutating func pruneUnownedArtifacts(now: Date = .now) {
        guard !artifacts.isEmpty else { return }
        let owners = Set(artifacts.values.map(\.messageID))
        var live = [UUID: (UUID, [ArtifactRef])]()
        for chat in app.chats {
            for message in chat.messages where owners.contains(message.id) && message.role != .system {
                if let presentation = message.presentation, context.mail[message.id] == nil {
                    live[message.id] = (chat.id, presentation.blocks.compactMap(\.artifact))
                }
            }
        }
        // A derived report is reachable through its original, never by a
        // fabricated block. Remove missing inputs before checking children.
        for record in artifacts.values where record.reportReceipt == nil {
            guard record.workspaceID == workspaceID, let (chatID, refs) = live[record.messageID],
                  chatID == record.chatID, refs.contains(record.ref), retainsArtifactSource(record),
                  record.expiresAt.map({ $0 > now }) ?? true else {
                artifacts[record.blobID] = nil
                continue
            }
        }
        let derived = artifacts.values.filter { $0.reportReceipt != nil }
        guard !derived.isEmpty else { return }
        let originals = Dictionary(grouping: artifacts.values.filter { $0.ref.revision == 1 }, by: { $0.ref.id })
        for record in derived {
            guard let receipt = record.reportReceipt, receipt.request.valid, record.workspaceID == workspaceID,
                  let (chatID, refs) = live[record.messageID], record.chatID == chatID,
                  context.requests[record.messageID]?.attemptID == receipt.attempt,
                  record.expiresAt.map({ $0 > now }) ?? true,
                  [receipt.request.report.reference, receipt.request.cover, receipt.request.canvas]
                    .compactMap({ $0 }).allSatisfy({ refs.contains($0) && originals[$0.id]?.count == 1 }) else {
                artifacts[record.blobID] = nil
                continue
            }
        }
    }
}

extension AidesService {
    private func currentArtifact(_ access: ArtifactAccess, deviceID: UUID) async throws -> (ArtifactRecord, Date?) {
        let state = await store.snapshot()
        let record = try state.requireArtifact(access, deviceID: deviceID)
        guard case .operation(let operation) = record.source else { return (record, state.artifactDeadline(record)) }
        // Operation receipts live in a separate SQLite table. A planned step
        // or model's assertion alone cannot authorize its output.
        return try await store.inspect { current, tx in
            guard try current.requireArtifact(access, deviceID: deviceID) == record,
                  let run = current.runs.first(where: { $0.id == record.messageID }),
                  try TaskLedger(tx).operations(run, in: current).entries.contains(where: {
                      $0.operation.id == operation && $0.status == .verified
                  }) else { throw ArtifactFileError.unavailable }
            return (record, current.artifactDeadline(record))
        }
    }

    func authorizedArtifact(_ access: ArtifactAccess, deviceID: UUID) async throws -> ArtifactDownload {
        try Task.checkCancellation()
        let (record, deadline) = try await currentArtifact(access, deviceID: deviceID)
        let files = ArtifactFiles(directory: host.directory)
        let data = try files.read(record)
        if record.reportReceipt != nil {
            let inputs = try await store.snapshot().requireWeeklyReport(access, record: record, deviceID: deviceID)
            guard try inputs.render(files: files) == data else { throw ArtifactFileError.invalid }
        }
        try Task.checkCancellation()
        guard try await currentArtifact(access, deviceID: deviceID) == (record, deadline),
              deadline.map({ $0 > .now }) ?? true else {
            throw ArtifactFileError.unavailable
        }
        let descriptor = ArtifactDescriptor(access: access, format: record.format, byteCount: record.byteCount,
                                            sha256: record.sha256, expiresAt: deadline)
        return ArtifactDownload(descriptor: descriptor, data: data)
    }

    func monitorArtifactRemovals() async {
        // Observe committed removals only. A failed transaction must leave all
        // previously reachable files intact. Expiration also runs when idle.
        let expiry = Task {
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                ticks += 1
                if ticks == 10 {
                    // Retry locked files and collect abandoned preparations.
                    _ = try? await store.collectArtifactFiles(directory: host.directory)
                    ticks = 0
                }
                if await store.snapshot().needsArtifactPruning {
                    try? await store.update { state in
                        state.pruneUnownedArtifacts()
                        state.revise()
                    }
                }
            }
        }
        defer { expiry.cancel() }
        await store.observingWrites { writes in
            var previous = Set(await store.snapshot().artifacts.keys)
            _ = try? await store.collectArtifactFiles(directory: host.directory)
            for await _ in writes {
                guard !Task.isCancelled else { return }
                let current = Set(await store.snapshot().artifacts.keys)
                if !previous.isSubset(of: current) {
                    _ = try? await store.collectArtifactFiles(directory: host.directory)
                }
                previous = current
            }
        }
    }
}
