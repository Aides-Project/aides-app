import AidesCore
import Foundation

/// Exact version and attempt that produced each input. A matching ID alone
/// must not reauthorize a later replacement from a different request.
struct WeeklyReportReceipt: Codable, Equatable, Sendable {
    let request: WeeklyReportRevisionRequest
    let attempt: UUID
    let reportDigest: String
    let coverDigest: String?
    let canvasDigest: String?
    let documentDigest: String
}

struct WeeklyReportInputs: Equatable, Sendable {
    let report: ArtifactRecord
    let cover: ArtifactRecord?
    let canvas: ArtifactRecord?
    let receipt: WeeklyReportReceipt
    let deadline: Date?
    let chinese: Bool

    init(_ request: WeeklyReportRevisionRequest, state: ServerState, device: UUID) throws {
        guard request.valid else { throw ArtifactFileError.unavailable }
        try self.init(checked: request, state: state, device: device)
    }

    init(original: ArtifactAccess, digest: String, state: ServerState, device: UUID) throws {
        guard original.purpose == .saveAs, original.reference.revision == 1 else { throw ArtifactFileError.unavailable }
        let request = WeeklyReportRevisionRequest(report: original, cover: nil, canvas: nil, plan: nil,
                                                   expectedDigest: digest)
        try self.init(checked: request, state: state, device: device)
    }

    private init(checked request: WeeklyReportRevisionRequest, state: ServerState, device: UUID) throws {
        let source = request.report
        guard let message = source.owningMessage(in: state.app), message.role == .assistant,
              let blocks = message.presentation?.blocks, let file = blocks.first(where: { $0.id == "weekly-report" }),
              file.kind == "file", file.artifact == source.reference, file.payload == nil, file.text == nil,
              ["阅读周报.md", "Weekly reading report.md"].contains(file.fallback),
              let pin = state.context.requests[source.messageID], pin.taskID == source.messageID,
              let attempt = pin.attemptID, pin.sensitiveReply == nil,
              state.context.traces[source.messageID]?.completedAtRevision != nil,
              let summary = blocks.first, summary.id.hasPrefix("src1:"), summary.id.hasSuffix(":summary"),
              state.canDisplayReplySource(summary, chat: source.chatID, task: source.messageID, device: device)
        else { throw ArtifactFileError.unavailable }
        let original = try state.requireArtifact(source, deviceID: device)
        guard original.format == .markdown, case let .document(id, version) = original.source,
              let doc = state.documents?.first(where: { $0.id == id && $0.version == version }),
              pin.basis?.allows(doc) == true else { throw ArtifactFileError.unavailable }
        report = original
        chinese = file.fallback == "阅读周报.md"
        if let ref = request.cover {
            let photo = try state.requireArtifact(request.access(ref, for: .export), deviceID: device)
            guard photo.format == .jpeg, case let .snapshot(_, reply) = photo.source, reply == message.id,
                  photo.messageID == pin.origin,
                  blocks.contains(where: { $0.kind == "gallery" && $0.artifact == ref }) else {
                throw ArtifactFileError.unavailable
            }
            cover = photo
        } else { cover = nil }
        if let ref = request.canvas {
            guard state.hasReportCanvasInput(pin), pin.selection?.reportCanvas?.allowExport == true,
                  blocks.contains(where: { $0.id == "weekly-forecast" && $0.kind == "canvas" && $0.artifact == ref })
            else { throw ArtifactFileError.unavailable }
            let work = try state.requireArtifact(request.access(ref, for: .export), deviceID: device)
            guard work.format == .canvas, work.source == original.source else { throw ArtifactFileError.unavailable }
            canvas = work
        } else { canvas = nil }
        receipt = WeeklyReportReceipt(request: request, attempt: attempt, reportDigest: original.sha256,
                                      coverDigest: cover?.sha256, canvasDigest: canvas?.sha256, documentDigest: doc.digest)
        deadline = [original, cover, canvas].compactMap { $0 }.compactMap(state.artifactDeadline).min()
        guard deadline.map({ $0 > .now }) ?? true else { throw ArtifactFileError.expired }
    }

    /// Recompute from the actual imported document using the same parser
    /// used at issuance. Neither the client preview nor model text is input.
    func render(files: ArtifactFiles) throws -> Data {
        guard case .document(let id, _) = report.source else { throw ArtifactFileError.invalid }
        let url = ComponentRegistry(workspace: files.directory).file(id)
        let bytes = try LocalImport.read(url, limit: 2 << 20)
        let original = try files.read(report)
        guard LocalImport.digest(bytes) == receipt.documentDigest,
              let csv = String(data: bytes, encoding: .utf8), let table = VerifiedReplyTable(csv: csv),
              table.weeklyReport(chinese: chinese) == original else { throw ArtifactFileError.invalid }
        if cover == nil && canvas == nil {
            guard receipt.request.expectedDigest == report.sha256 else { throw ArtifactFileError.invalid }
            return original
        }
        if let canvas {
            let document = try CanvasDocument.decode(files.read(canvas))
            guard let plan = WeeklyCanvasPlan(document: document), table.weeklyReading?.readingPlan == plan else {
                throw ArtifactFileError.invalid
            }
        }
        guard let data = try WeeklyReportRevision.markdown(original: original, coverJPEG: cover.map(files.read),
                                                            plan: receipt.request.plan),
              ArtifactFormat.digest(data) == receipt.request.expectedDigest else { throw ArtifactFileError.invalid }
        return data
    }
}

extension ServerState {
    /// These exports have no standalone message. Resolve the live parent
    /// and every sibling again, including the canvas-specific export grant.
    func requireWeeklyReport(_ access: ArtifactAccess, record: ArtifactRecord, deviceID: UUID) throws -> WeeklyReportInputs {
        guard let receipt = record.reportReceipt, access.reference.revision > 1, access.purpose == .saveAs,
              access == receipt.request.access(record.ref, for: .saveAs),
              record.ref.id == receipt.request.report.reference.id, record.format == .markdown,
              record.sha256 == receipt.request.expectedDigest, record.workspaceID == access.workspaceID,
              record.areaID == access.areaID, record.chatID == access.chatID, record.messageID == access.messageID,
              artifacts[record.blobID] == record else { throw ArtifactFileError.unavailable }
        try record.checkLifetime()
        let inputs = try WeeklyReportInputs(receipt.request, state: self, device: deviceID)
        guard inputs.receipt == receipt, inputs.report.source == record.source,
              inputs.report.projectID == record.projectID,
              record.ref.revision <= (inputs.report.lastReportRevision ?? 1) else { throw ArtifactFileError.unavailable }
        return inputs
    }
}

extension AidesService {
    func reviseWeeklyReport(_ request: WeeklyReportRevisionRequest, device: UUID, credentialHash: String) async throws -> ArtifactAccess {
        try Task.checkCancellation()
        let state = await store.snapshot()
        guard state.tokenOwners[credentialHash] == device else { throw ArtifactFileError.unavailable }
        let expected = try WeeklyReportInputs(request, state: state, device: device)
        let files = ArtifactFiles(directory: host.directory)
        let data = try expected.render(files: files)
        let source = expected.report
        if let prior = state.artifacts.values.first(where: { $0.reportReceipt == expected.receipt }) {
            let current = await store.snapshot()
            let access = request.access(prior.ref, for: .saveAs)
            guard current.tokenOwners[credentialHash] == device, try files.read(prior) == data else {
                throw ArtifactFileError.unavailable
            }
            _ = try current.requireWeeklyReport(access, record: prior, deviceID: device)
            return access
        }
        let version = try files.prepare(data: data, format: .markdown, workspaceID: source.workspaceID,
                                        chatID: source.chatID, messageID: source.messageID, areaID: source.areaID,
                                        projectID: source.projectID, source: source.source, expiresAt: expected.deadline,
                                        replacing: source, reportReceipt: expected.receipt)
        defer { withExtendedLifetime(version) {} }
        return try await store.update { current in
            try Task.checkCancellation()
            guard current.tokenOwners[credentialHash] == device else { throw ArtifactFileError.unavailable }
            // A retry after a lost response and concurrent identical exports
            // return the same immutable revision, even from different clients.
            if let prior = current.artifacts.values.first(where: { $0.reportReceipt == expected.receipt }) {
                let access = request.access(prior.ref, for: .saveAs)
                _ = try current.requireWeeklyReport(access, record: prior, deviceID: device)
                return access
            }
            guard try WeeklyReportInputs(request, state: current, device: device) == expected else {
                throw ArtifactFileError.conflict
            }
            let siblings = current.artifacts.values.filter { $0.ref.id == source.ref.id }
            guard siblings.count < MessagePresentationLimits.maxBlocks,
                  siblings.reduce(data.count, { $0 + $1.byteCount }) <= MessagePresentationLimits.maxFileBytes
            else { throw ArtifactFileError.unavailable }
            try version.insert(into: &current.artifacts)
            current.artifacts[source.blobID]?.lastReportRevision = version.record.ref.revision
            let issued = request.access(version.record.ref, for: .saveAs)
            _ = try current.requireWeeklyReport(issued, record: version.record, deviceID: device)
            // No conversation mutation or public revision bump. This private
            // index update must not invalidate the preview it just verified.
            return issued
        }
    }
}
