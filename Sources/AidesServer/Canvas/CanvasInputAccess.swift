import AidesCore
import Foundation

extension ServerState {
    func hasCanvasSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile) -> Bool {
        guard ChatProjection.available, let choice = selection.scopedCanvasSummary,
              let scope = try? resolve(chat) else { return false }
        return canvasSource(choice, scope: scope, local: model.kind.isLocal, basis: nil)
    }

    func hasReportCanvasSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile) -> Bool {
        guard ChatProjection.available, let choice = selection.reportCanvas,
              selection.acceptsReport(local: model.kind.isLocal),
              selection.acceptsAnalysis(local: model.kind.isLocal),
              let scope = try? resolve(chat) else { return false }
        return canvasSource(choice, scope: scope, local: true, basis: nil)
    }

    /// Unlike a model-authored dashboard, this work has a fixed program.
    /// Other explicitly approved inputs can coexist but never enter its snapshot.
    func hasReportCanvasInput(_ request: ContextRequest) -> Bool {
        guard let selection = request.selection, let choice = selection.reportCanvas,
              let basis = request.basis, basis.target.provider.isLocal,
              selection.acceptsReport(local: true), selection.acceptsAnalysis(local: true),
              basis.selectionDigest == (try? TaskBasis.fingerprint(request.selection)),
              request.scope.workspaceID == workspaceID, request.scope.areaID != nil,
              context.mail[request.taskID] == nil, (try? requirePairedDevice(request.deviceID)) != nil
        else { return false }
        return canvasSource(choice, scope: request.scope, local: true, basis: basis)
    }

    /// Re-evaluate the *same* connector and imported version. A second
    /// connector for the collection must never revive a cancelled grant.
    private func canvasSource(_ choice: CanvasSummarySelection, scope: ResolvedScope,
                              local: Bool, basis: TaskBasis?) -> Bool {
        guard let binding = bindings?.first(where: { $0.id == choice.bindingID }),
              binding.kind == .connector, binding.enabled, binding.area == scope.areaID,
              binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }),
              local || binding.eligible, componentsAllowed(binding), bindingInTime(binding.id),
              let package = installed?[binding.component],
              basis?.allows(binding, package: package) != false,
              basis == nil || basis?.epoch(for: binding) == componentEpoch(binding),
              let doc = contextDocuments(binding, local: local).first(where: { $0.id == choice.documentID }),
              doc.name.lowercased().hasSuffix(".csv"), doc.version == choice.version,
              basis?.allows(doc) != false else { return false }
        return true
    }

    func hasCanvasInput(_ request: ContextRequest) -> Bool {
        guard let choice = request.selection?.scopedCanvasSummary, let basis = request.basis,
              basis.selectionDigest == (try? TaskBasis.fingerprint(request.selection)),
              basis.attachmentDigest == nil, request.projectWork == nil,
              request.deviceTurn?.action == nil, request.deviceTurn?.target == nil,
              request.deviceTurn?.clarify != true, context.mail[request.taskID] == nil,
              pendingChatAttachments?[request.taskID] == nil,
              request.scope.workspaceID == workspaceID, request.scope.areaID != nil,
              (try? requirePairedDevice(request.deviceID)) != nil else { return false }
        return canvasSource(choice, scope: request.scope, local: basis.target.provider.isLocal, basis: basis)
    }

    /// Lifecycle check deliberately permits archival. Reading or running
    /// additionally needs an open chat, an active viewer and a live citation.
    func hasCanvasSource(_ record: ArtifactRecord) -> Bool {
        guard record.format == .canvas, case let .document(id, version) = record.source,
              let request = context.requests[record.messageID], request.taskID == record.messageID,
              request.scope.workspaceID == record.workspaceID, request.scope.chatID == record.chatID,
              request.scope.areaID == record.areaID, request.scope.projectID == record.projectID,
              let choice = request.selection?.scopedCanvasSummary ?? request.selection?.reportCanvas,
              choice.documentID == id, choice.version == version,
              let trace = context.traces[record.messageID], trace.restricted,
              trace.sources.contains(where: {
                  $0.kind == .reference && $0.location.id == id && $0.location.version == version
              }) else { return false }
        return request.selection?.reportCanvas == nil ? hasCanvasInput(request) : hasReportCanvasInput(request)
    }

    func allowsCanvasArtifact(_ record: ArtifactRecord, purpose: ArtifactPurpose, device: UUID) -> Bool {
        guard (try? requirePairedDevice(device)) != nil, hasCanvasSource(record),
              let chat = app.chats.first(where: { $0.id == record.chatID }), chat.archivedAt == nil,
              let request = context.requests[record.messageID],
              let scope = try? resolve(chat), request.accepts(scope) else { return false }
        switch purpose {
        case .display, .run: return true
        case .export: return (request.selection?.scopedCanvasSummary ?? request.selection?.reportCanvas)?.allowExport == true
        case .edit, .saveAs, .copy, .cite, .model: return false
        }
    }
}
