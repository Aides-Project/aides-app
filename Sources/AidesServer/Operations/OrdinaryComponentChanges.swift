import AidesCore
import Foundation

extension ComponentContextRead {
    func requiresOrdinaryStorageReview(_ request: ContextRequest) -> Bool {
        request.basis?.defaultTools == true && mutatingAction && !privateTurn &&
            descriptor["execution"]?["adapter"] == .string("storage")
    }

    /// An approval moves to a fresh run attempt only through its own
    /// persisted receipt. Reissuing the same arguments is not a handoff.
    func checkStorageProposal(_ payload: CJ, id: UUID, request: ContextRequest, in state: ServerState) throws {
        guard payload["readOnly"] == .bool(false),
              payload["proposalWorkspace"]?.uuid == request.scope.workspaceID,
              payload["proposalSequence"]?.intValue == request.steering.sequence,
              let original = payload["proposalAttempt"]?.uuid else { throw ComponentAdapterError.denied }
        guard let row = state.components.receipts[id] else {
            guard original == request.attemptID else { throw ComponentAdapterError.denied }
            return
        }
        guard row["source"] == .string("agent"), row["task"]?.uuid == request.taskID,
              row["attempt"]?.uuid == original,
              row["digest"]?.text == (try TaskBasis.fingerprint(payload)) else { throw ComponentAdapterError.denied }
        if row["approved"] == .bool(true) || row["status"] == .string("dispatching") {
            guard let approver = row["approver"]?.uuid, row["decisionTime"]?.intValue != nil
            else { throw ComponentAdapterError.denied }
            try state.requirePairedDevice(approver)
        }
    }

    /// Workspace material is never itself an action grant. An already
    /// authorized local manager may receive a *proposal* on this task.
    /// OperationGateway still checks the exact target and requires approval.
    func permitsReviewedStorageWriteAfterWorkspace(_ request: ContextRequest) -> Bool {
        guard request.permitsDefaultTools, request.basis?.defaultTools == true,
              request.basis?.permitsAreaTool(binding.id) == true, request.scope.areaID == binding.area,
              !request.steering.readOnly, !request.steering.noLookup,
              !accountBound, !privateTurn, !managedUse, descriptor["connection"] == nil,
              let dataset = storageDataset, revision != nil, mutatingAction,
              let execution = descriptor["execution"], execution["adapter"] == .string("storage"),
              execution["proposes"] == nil, let effects = descriptor["effects"]?.strings, !effects.isEmpty
        else { return false }
        // A required reference must survive the entire task. Never write
        // through a pinned original that this change would invalidate.
        for source in request.selection?.workspaceSources ?? [] {
            guard source.area == binding.area, source.kind != .record || source.id != dataset else { return false }
        }
        switch execution["action"]?.text {
        case "commit": return Set(effects).isSubset(of: ["create", "update"])
        case "delete": return effects == ["delete"]
        default: return false
        }
    }
}

/// A transient, one-cell alternative to constructing a full storage record.
/// Only the planner sees the random reference. Neither the row identifier nor
/// sibling fields are added to the model's projection or its checkpoint.
struct OrdinaryComponentCell: Sendable {
    let handle = "c" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    let read: SourceLocation
    let write: SourceLocation
    let fingerprint: String
    private let attempt: UUID
    private let dataset: UUID
    private let collection: String
    private let revision: Int
    private let field: String
    private let rowID: String
    private let original: String

    init?(request: ContextRequest, catalog: TurnCatalog, reader: ComponentContextRead, page: RecordRestriction,
          result: CJ, projection: CJ, key: String, in state: ServerState) {
        // Never infer a writable cell from the title default, a count,
        // an incomplete page, or one of multiple possible targets.
        guard reader.workspaceSafeList, let attempt = request.attemptID,
              let dataset = reader.storageDataset, let field = page.requestedColumn,
              !["id", "version", "sensitive", "private", "localOnly", "eligible", "outbound"].contains(field),
              let execution = reader.descriptor["execution"], let collection = execution["collection"]?.stringValue,
              projection["total"] == .int(1), projection["partial"] == .bool(false),
              let projected = projection["items"]?.list.first?[field], projected != .null,
              let id = result["items"]?.list.first?["id"]?.stringValue,
              let source = try? state.storageAccess(reader.binding, execution: execution),
              source.projection == nil, source.dataset.id == dataset, source.dataset.revision == page.revision,
              let row = source.dataset.records[collection]?.first(where: { $0["id"] == .string(id) }),
              row[field] == projected, row["version"]?.intValue != nil,
              (try? AgentProjection.publicResult(row)) == row,
              let original = try? TaskBasis.fingerprint(row) else { return nil }
        let choices = catalog.operations.filter { candidate in
            candidate.binding.id == reader.binding.id && candidate.storageDataset == dataset &&
            candidate.revision == page.revision && candidate.permitsReviewedStorageWriteAfterWorkspace(request) &&
            candidate.descriptor["execution"]?["collection"] == .string(collection) &&
            candidate.descriptor["execution"]?["action"] == .string("commit") &&
            candidate.descriptor["effects"]?.strings.contains("update") == true &&
            candidate.descriptor["input"]?["properties"]?["reviewedCell"] == nil
        }
        guard choices.count == 1, let editor = choices.first, catalog.unambiguous(editor),
              let action = editor.descriptor["execution"],
              let target = try? state.storageAccess(editor.binding, execution: action),
              target.projection == nil, target.dataset.id == dataset,
              target.dataset.manager?.uuidString == editor.binding.component else { return nil }
        self.read = reader.location
        self.write = editor.location
        self.fingerprint = key
        self.attempt = attempt
        self.dataset = dataset
        self.collection = collection
        self.revision = page.revision
        self.field = field
        self.rowID = id
        self.original = original
    }

    func proposal(_ input: CJ, action: ComponentContextRead, request: ContextRequest, in state: ServerState) throws -> CJ {
        guard request.attemptID == attempt, action.location == write,
              action.permitsReviewedStorageWriteAfterWorkspace(request), action.storageDataset == dataset,
              let execution = action.descriptor["execution"], execution["collection"] == .string(collection),
              execution["action"] == .string("commit"), action.descriptor["effects"]?.strings.contains("update") == true,
              input.objectValue?.count == 2, input["reviewedCell"] == .string(handle), let value = input["value"],
              value.objectValue == nil, value.arrayValue == nil, value != .null else { throw LookupFailure.invalidResponse }
        let access = try state.storageAccess(action.binding, execution: execution)
        guard access.projection == nil, access.dataset.revision == revision, access.dataset.id == dataset,
              let row = access.dataset.records[collection]?.first(where: { $0["id"] == .string(rowID) }),
              try TaskBasis.fingerprint(row) == original, var fields = row.objectValue,
              let schema = access.dataset.definition["collections"]?.list.first(where: {
                  $0["id"] == .string(collection)
              })?["schema"]?["properties"]?[field] else { throw ComponentAdapterError.conflict }
        // A bad replacement value is an invalid proposal, not a change to
        // the component's authority. Do not send it for human approval.
        guard (try? ComponentSchema.check(value, schema)) != nil else { throw LookupFailure.invalidResponse }
        fields[field] = value
        let change = CJ.object(["revision": .int(revision), "records": .array([.object(fields)])])
        // The original review panel must be able to show the complete
        // normalized parameters; never substitute a digest or a row count.
        guard try AgentProjection.publicResult(change) == change,
              try JSONEncoder().encode(change).count <= 8192 else { throw ComponentAdapterError.denied }
        return change
    }
}

/// Retire an old revision only when this task's own atomic storage receipts
/// prove the entire transition to the current revision. This cannot renew the
/// frozen workspace grant. New reads still need a live component capability.
struct OrdinaryComponentChanges {
    private var replaced = [UUID: Set<Int>]()

    init(_ request: ContextRequest, catalog: TurnCatalog, rows: [(UUID, CJ)], state: ServerState) throws {
        guard request.basis?.defaultTools == true else { return }
        var latest = [UUID: Int]()
        for (_, row) in rows where row["status"] == .string("ok") {
            guard let binding = row["binding"]?.uuid,
                  let action = catalog.operations.first(where: {
                      $0.binding.id == binding && $0.id == row["operation"]?.text
                  }), let dataset = action.storageDataset, action.requiresOrdinaryStorageReview(request) else { continue }
            guard row["device"]?.uuid == request.deviceID, row["approver"]?.uuid != nil, row["decisionTime"]?.intValue != nil,
                  row["attempt"]?.uuid != nil, row["proposalWorkspace"]?.uuid == request.scope.workspaceID,
                  row["proposalSequence"]?.intValue == 0,
                  row["version"]?.intValue == action.binding.version,
                  row["generation"] == (action.binding.generation.map(CJ.id) ?? .null),
                  row["requestDigest"]?.text == (try state.actionStamp(request)),
                  let evidence = row["evidence"],
                  row["resultDigest"]?.text == (try TaskBasis.fingerprint(evidence)),
                  let before = row["revisions"]?[dataset.uuidString]?.intValue, before >= 0,
                  let after = evidence["revision"]?.intValue, after >= before,
                  let count = evidence["changed"]?.intValue, count >= 0,
                  after - before == (count == 0 ? 0 : 1)
            else { throw UnconfirmedEffect() }
            latest[dataset] = max(latest[dataset] ?? after, after)
            if count > 0, !replaced[dataset, default: []].insert(before).inserted {
                throw UnconfirmedEffect()
            }
        }
        for (dataset, revision) in latest {
            guard state.components.datasets[dataset]?.revision == revision else {
                throw StorageError("Saved data changed after commit. Verify the current records.")
            }
            if let previous = replaced[dataset], let first = previous.min(),
               revision - first != previous.count { throw UnconfirmedEffect() }
        }
    }

    func retired(_ source: WorkspaceSource) -> Bool {
        source.kind == .record && replaced[source.id]?.contains(source.version) == true
    }

    func retired(_ target: SourceLocation, revision: Int, catalog: TurnCatalog) throws -> Bool {
        guard !replaced.isEmpty, let id = try catalog.operation(target).storageDataset else { return false }
        return replaced[id]?.contains(revision) == true
    }

    /// Keep unrelated hits on the same directory page. Discard the old
    /// handle and text even when a record still exists under the same ID.
    func retainingCurrent(_ read: VerifiedEvidence.Read) -> VerifiedEvidence.Read? {
        if let source = read.target?.workspaceSource, retired(source) { return nil }
        guard read.operation == .search_workspace else { return read }
        let points = read.points.filter { $0.location.workspaceSource.map(retired) != true }
        guard points.count < read.points.count else { return read }
        return .init(operation: read.operation, target: read.target, fingerprint: read.fingerprint,
                     outcome: .directoryOnly, points: points)
    }
}
