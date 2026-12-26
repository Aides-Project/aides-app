import AidesCore
import AidesExecution
import Foundation

/// Never Codable. The host keeps the selected values within the current
/// attempt. A source token is a proposal selector, never an authorization.
struct CanvasInputGrant: Sendable {
    let key: String
    private let choice: CanvasSummarySelection
    private let digest: String
    private let summary: VerifiedReplyTable
    private let input: ComponentJSON
    private let capturedAt: Date

    init?(selection: TurnSelection?, plan: ContextPlan) {
        guard let choice = selection?.scopedCanvasSummary, plan.purpose == .reply,
              PresentationSelection.requestsCanvas(plan.input.currentMessage.text),
              plan.input.currentMessage.role == .user, plan.trace.restricted,
              plan.input.attachments.isEmpty, plan.input.excerpts.isEmpty,
              plan.trace.attachmentLabels?.isEmpty != false, plan.coverage.missing == 0,
              !plan.dependencies.mail, !plan.dependencies.deviceOperation,
              plan.dependencies.taskID != nil, plan.dependencies.attemptID != nil,
              plan.dependencies.lookup.isEmpty, plan.dependencies.explicitReference == nil,
              !Task.isCancelled else { return nil }

        let use = SourceUse.document(choice.documentID, choice.version, .full)
        let refs = plan.trace.sources.filter { $0.kind == .reference }
        guard let first = refs.first, refs.count <= 32, plan.dependencies.mandatory == [use],
              Set(refs.map(\.id)).count == refs.count else { return nil }
        let blocks = Dictionary(grouping: plan.input.blocks, by: \.citation)
        var csv = ""
        for (index, ref) in refs.enumerated() {
            guard ref.location.id == choice.documentID, ref.location.version == choice.version,
                  ref.location.position.hasSuffix(" · " + String(index + 1)),
                  ref.id.first == "R", (2...8).contains(ref.id.utf8.count),
                  ref.id.utf8.dropFirst().allSatisfy({ (48...57).contains($0) }),
                  plan.dependencies.blocks[ref.id] == [use], blocks[ref.id]?.count == 1,
                  let block = blocks[ref.id]?.first, block.kind == .reference else { return nil }
            // Passage.parse keeps a 10% overlap. Validate the reconstructed
            // bytes against the immutable library digest before publication.
            if index + 1 == refs.count { csv += block.text }
            else {
                let count = block.text.count
                guard count == 600 || count == 1500 else { return nil }
                csv += block.text.dropLast(count / 10)
            }
        }
        guard let table = VerifiedReplyTable(csv: csv), let input = Self.aggregate(table) else { return nil }
        self.key = first.id
        self.choice = choice
        self.digest = LocalImport.digest(Data(csv.utf8))
        self.summary = table
        self.input = input
        self.capturedAt = .now
    }

    /// Do not interpolate any user-supplied headings, values, filenames,
    /// preferences or unrelated history into an executable author's context.
    private static func schema(_ key: String) -> ContextBlock {
        ContextBlock(.reference, citation: key, label: "Approved summary",
                     text: "Runtime input only. Category totals. Values withheld.")
    }

    static func isSchemaOnly(_ plan: ContextPlan) -> Bool {
        let input = plan.input
        let blocks = input.blocks.filter { $0.citation != DeviceTurn.citation }
        guard plan.trace.restricted, blocks.count == 1, let block = blocks.first,
              block == schema(block.citation), input.history.isEmpty, input.preference == nil,
              input.excerpts.isEmpty, input.attachments.isEmpty, !plan.dependencies.mail,
              !plan.dependencies.deviceOperation, plan.dependencies.lookup.isEmpty else { return false }
        if let grant = plan.canvasInput { return block.citation == grant.key }
        return plan.presentationOffer == nil // a retry after dropping optional instructions
    }

    func schemaOnly(_ original: ModelContext) -> ModelContext {
        let schema = Self.schema(key)
        let device = original.blocks.filter { $0.kind == .progress && $0.citation == DeviceTurn.citation }
        let input = ModelContext(applicationInstructions: original.applicationInstructions,
                                 currentMessage: original.currentMessage)
        return input.including([schema] + device, localOnly: original.localOnly, removalOrder: [])
    }

    var guidance: String {
        """
        A canvas block MUST set source to \(key). Use input.rows, an array of [category string, total number]
        pairs provided only at runtime. input.columns is ["category","total"]. Compute filters and results from
        input.rows on every event. Set state.rows to the current filtered subset, keeping each [category,total] pair unchanged.
        No literals for source values. Do not invent values, names or findings.
        Do not embed the data, source token or input in your payload or prose.
        """
    }

    func matches(_ selection: TurnSelection?) -> Bool { choice == selection?.scopedCanvasSummary }

    func table(for doc: LibraryDocument) -> VerifiedReplyTable? {
        guard doc.id == choice.documentID, doc.version == choice.version,
              doc.digest == digest, doc.name.lowercased().hasSuffix(".csv") else { return nil }
        return summary
    }

    func attachment(_ block: PresentationProposal.Block, source: ArtifactSource,
                    table: VerifiedReplyTable, chinese: Bool) -> ReplyAttachment? {
        guard !Task.isCancelled, block.kind == "canvas", block.source == key,
              source == .document(documentID: choice.documentID, version: choice.version),
              table.columns == summary.columns, table.rows == summary.rows,
              let payload = block.payload, let work = try? CanvasWork.proposal(payload) else { return nil }
        let scope = chinese ? "所选 CSV 的分类合计" : "Category totals from the selected CSV"
        let snapshot = CanvasSnapshot(basis: .verified, scope: scope, capturedAt: capturedAt, input: input)
        let document = CanvasDocument(work: work, snapshot: snapshot)
        guard let data = try? document.encoded(validators: .standard) else { return nil }
        return ReplyAttachment(data: data, format: .canvas, source: source)
    }

    /// Exactly one categorical dimension and one additive measure. Never
    /// infer a measure from arbitrary columns or relay additional cells.
    static func aggregate(_ table: VerifiedReplyTable) -> ComponentJSON? {
        let names = table.columns.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard names.count == 2, ["category", "group", "分类", "类别", "分组"].contains(names[0]),
              ["sum", "total", "count", "合计", "总计", "数量"].contains(names[1]) else { return nil }
        var totals = [String: Decimal]()
        var order = [String]()
        for row in table.rows {
            let category = row[0].trimmingCharacters(in: .whitespaces)
            let number = row[1]
            guard (1...64).contains(category.utf8.count),
                  category.range(of: #"^[\p{L}\p{N}][\p{L}\p{N} _-]{0,31}$"#, options: .regularExpression) != nil,
                  number.utf8.count <= 24,
                  number.range(of: #"^-?[0-9]{1,12}(?:\.[0-9]{1,6})?$"#, options: .regularExpression) != nil,
                  let value = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
            if totals[category] == nil { order.append(category) }
            totals[category, default: 0] += value
            guard order.count <= 256 else { return nil }
        }
        var rows = [ComponentJSON]()
        for category in order {
            guard let total = totals[category] else { return nil }
            let n = NSDecimalNumber(decimal: total).doubleValue
            guard n.isFinite, abs(n) <= 1e12 else { return nil }
            rows.append(.array([.string(category), .number(n)]))
        }
        guard !rows.isEmpty else { return nil }
        return .object(["columns": .array([.string("category"), .string("total")]), "rows": .array(rows)])
    }
}
