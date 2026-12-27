import AidesCore
import Foundation

extension ServerState {
    /// Metadata for an authenticated chooser. A page grant never turns a
    /// connector into an Agent tool or approves sending any rows to a model.
    func analysisWidgetOptions(in scope: ResolvedScope, locale: String? = nil) -> [TurnOption] {
        guard ChatProjection.available, scope.areaID != nil else { return [] }
        var offered = [UUID: TurnOption]()
        for page in bindings ?? [] where page.kind == .widget && page.area == scope.areaID && page.enabled {
            guard page.projects.isEmpty || page.projects.contains(where: { $0 == scope.projectID }),
                  let binding = try? pageConnector(page), offered[binding.id] == nil,
                  let widget = try? analysisWidget(binding: binding, scope: scope, locale: locale), widget.page.id == page.id else {
                continue
            }
            offered[binding.id] = TurnOption(binding.id, .progress, widget.title, "",
                                             eligible: false, version: binding.version)
        }
        return offered.values.sorted { $0.label != $1.label ? $0.label < $1.label : $0.id.uuidString < $1.id.uuidString }
    }

    /// Freeze the page, underlying connector, installation and dataset
    /// revisions. Persist only a commitment, never a widget result or title.
    func analysisWidgetGrant(_ id: UUID, scope: ResolvedScope) throws
        -> (page: ComponentBinding, binding: ComponentBinding, stamp: String) {
        let binding = try activeBinding(id)
        let page = try analysisWidget(binding: binding, scope: scope).page
        guard ChatProjection.available, scope.workspaceID == workspaceID,
              page.kind == .widget, binding.area == scope.areaID, page.area == scope.areaID,
              binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }),
              page.projects.isEmpty || page.projects.contains(where: { $0 == scope.projectID }),
              try pageConnector(page).id == id, try activeBinding(page.id).version == page.version else {
            throw ComponentAdapterError.denied
        }
        let revisions = try datasetRevisions(binding)
        guard !revisions.isEmpty else { throw ComponentAdapterError.denied }
        let stamp = try TaskBasis.fingerprint([pageGrant(page, binding), TaskBasis.fingerprint(revisions)])
        return (page, binding, stamp)
    }

    /// The display route must independently check its authenticated viewer
    /// and recheck this pointer before presenting a result.
    func selectedAnalysisWidget(_ request: ContextRequest) throws -> (page: ComponentBinding, binding: ComponentBinding) {
        let denied = ComponentAdapterError.denied
        try requirePairedDevice(request.deviceID)
        try request.validateFormat()
        guard let pin = context.requests[request.taskID], pin.attemptID != nil, pin.attemptID == request.attemptID,
              pin.origin == request.origin, pin.scope == request.scope, pin.deviceID == request.deviceID,
              pin.needsNewApproval != true, pin.handoffDigest == nil, pin.sensitiveReply == nil,
              context.mail[pin.taskID] == nil, let basis = pin.basis, basis.target.provider.isLocal,
              try TaskBasis.fingerprint(basis) == TaskBasis.fingerprint(request.basis),
              let selection = pin.selection, let id = selection.analysisConnector, selection.acceptsReport(local: true),
              try TaskBasis.fingerprint(selection) == basis.selectionDigest,
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              pin.accepts(try resolve(chat)),
              let run = runs.first(where: { $0.id == pin.taskID && $0.chatID == chat.id }),
              run.status == .running || run.status == .completed, !run.approvedCloud,
              run.inputMessageID == pin.origin, chat.messages.contains(where: run.matches) else { throw denied }
        let grant = try analysisWidgetGrant(id, scope: pin.scope)
        guard grant.stamp == basis.displayWidgetStamp,
              let package = installed?[grant.binding.component],
              basis.allows(grant.binding, package: package), basis.allows(grant.page, package: package),
              basis.epoch(for: grant.binding) == componentEpoch(grant.binding) else { throw denied }
        return (grant.page, grant.binding)
    }
}
