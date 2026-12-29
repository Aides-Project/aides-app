import AidesCore
import Foundation

/// Host-owned output of a typed renderer. Files are never allocated from
/// client paths, model-supplied UUIDs or arbitrary model-provided MIME types.
struct ReplyAttachment: Sendable {
    let data: Data
    let format: ArtifactFormat
    let source: ArtifactSource
    let expiresAt: Date?
    let replacing: ArtifactRecord?

    init(data: Data, format: ArtifactFormat, source: ArtifactSource, expiresAt: Date? = nil,
         replacing: ArtifactRecord? = nil) {
        self.data = data
        self.format = format
        self.source = source
        self.expiresAt = expiresAt
        self.replacing = replacing
    }

    private static func exampleCanvas(_ payload: ComponentJSON) -> Self? {
        guard let work = try? CanvasWork.proposal(payload) else { return nil }
        let snapshot = CanvasSnapshot(basis: .example, scope: "Example", capturedAt: .now, input: .object([:]))
        let document = CanvasDocument(work: work, snapshot: snapshot)
        guard let data = try? document.encoded(validators: .standard) else { return nil }
        return .init(data: data, format: .canvas, source: .generated)
    }

    fileprivate static func resolve(_ block: PresentationProposal.Block, plan: ContextPlan,
                                    projection: TrustedReplyProjection) -> Self? {
        if block.source != nil {
            guard ["file", "chart", "canvas"].contains(block.kind) else { return nil }
            return projection.attachment(block)
        }
        // This attempt explicitly authorized a generated example and bounded
        // overrides. Keep its reply out of history replay. Only a draft is
        // created here, never an automatic replacement of the original.
        if let grant = plan.dependencies.canvasRevision {
            guard block.kind == "canvas", grant.record.source == .generated,
                  plan.canvasInput == nil, plan.presentationOffer?.sources.isEmpty == true,
                  let payload = block.payload else { return nil }
            return .exampleCanvas(payload)
        }
        // A restricted turn cannot launder sensitive source data into an
        // unrestricted generated file by omitting the proposed source.
        guard !plan.trace.restricted, plan.canvasInput == nil, plan.presentationOffer?.sources.isEmpty != false,
              let payload = block.payload else { return nil }
        switch block.kind {
        case "chart": return .exampleChart(payload)
        case "canvas": return .exampleCanvas(payload)
        default: return nil
        }
    }
}

/// Kept alive through the state store's commit so a concurrent collector
/// cannot remove a staged file while SQLite is publishing its reference.
struct PreparedReply: Sendable {
    fileprivate let owner: AttemptToken
    fileprivate let callID: UUID
    fileprivate let original: String
    let text: String
    fileprivate let projection: TrustedReplyProjection?
    fileprivate let blocks: [MessageBlock]
    fileprivate let objects: [PreparedArtifact]

    /// The plain-text fallback and the rich reply must lose source access
    /// together. A late revocation cannot leave the derived amount in text.
    func validatedText(claim: ClaimedReply, trace: ContextTrace, state: ServerState) -> String {
        if let projection, let unavailable = projection.totalUnavailable,
           !projection.isCurrent(claim: claim, trace: trace, state: state) { return unavailable }
        return text
    }

    func matches(_ claim: ClaimedReply, _ result: CallResult) -> Bool {
        owner == claim.owner && callID == result.id && original.utf8.elementsEqual(result.output.text.utf8)
    }
}

extension ServerState {
    private func presentationEligible(_ claim: ClaimedReply, _ plan: ContextPlan) -> Bool {
        let id = claim.run.id
        return plan.purpose == .reply && !plan.dependencies.mail && context.mail[id] == nil &&
            context.requests[id]?.usesPreferredName != true &&
            matchesReplyPhotos(claim, plan) && !Task.isCancelled
    }

    /// Parse once against the final offer. No artifact is staged until the
    /// isolated compile-only check has finished, outside the state transaction.
    func checkedReply(claim: ClaimedReply, result: CallResult, plan: ContextPlan, workspace: URL,
                      compile: CanvasReplyIssue.Compiler) async throws -> (PreparedReply, CanvasReplyIssue?) {
        let dependencies = plan.dependencies
        if dependencies.taskID != nil || dependencies.attemptID != nil {
            guard dependencies.taskID == claim.owner.taskID, dependencies.attemptID == claim.owner.attemptID,
                  plan.input.currentMessage.sourceMessageID.map({ $0 == claim.origin }) != false,
                  (try? claim.index(in: self)) != nil else { throw ObsoleteAttempt() }
        }
        let offer = presentationEligible(claim, plan) ? plan.presentationOffer : nil
        let proposal = PresentationProposal.parse(result.output.text, offer: offer, question: plan.input.currentMessage.text)
        var issue: CanvasReplyIssue?
        if offer?.kinds.contains("canvas") == true, ChatProjection.available,
           (try? claim.index(in: self)) != nil {
            issue = try await CanvasReplyIssue.check(proposal, compile: compile)
        }
        return (prepareReply(claim: claim, result: result, plan: plan, workspace: workspace,
                             proposal: proposal, issue: issue), issue)
    }

    #if DEBUG
    // Storage tests exercise staging and rollback separately from the runtime.
    func prepareReply(claim: ClaimedReply, result: CallResult, plan: ContextPlan, workspace: URL) -> PreparedReply {
        let offer = presentationEligible(claim, plan) ? plan.presentationOffer : nil
        let proposal = PresentationProposal.parse(result.output.text, offer: offer, question: plan.input.currentMessage.text)
        return prepareReply(claim: claim, result: result, plan: plan, workspace: workspace,
                            proposal: proposal, issue: nil)
    }
    #endif

    private func prepareReply(claim: ClaimedReply, result: CallResult, plan: ContextPlan, workspace: URL,
                              proposal: PresentationProposal, issue: CanvasReplyIssue?) -> PreparedReply {
        let id = claim.run.id
        let eligible = presentationEligible(claim, plan)
        var answer = issue?.message(chinese: plan.presentationOffer?.chinese == true) ?? proposal.text
        func prepared(_ projection: TrustedReplyProjection? = nil, _ blocks: [MessageBlock] = [],
                      _ files: [PreparedArtifact] = []) -> PreparedReply {
            .init(owner: claim.owner, callID: result.id, original: result.output.text, text: answer,
                  projection: projection, blocks: blocks, objects: files)
        }
        if let issue, issue != .unavailable { return prepared() }
        if eligible, let question = plan.chartClarification {
            answer = question
            return prepared()
        }
        guard eligible, ChatProjection.available || plan.checksPlainTotal, (try? claim.index(in: self)) != nil,
              let chat = app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
              let scope = try? resolve(chat) else { return prepared() }

        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: self)
        guard ChatProjection.available else {
            answer = projection.verifiedTotal ?? projection.totalUnavailable ?? answer
            return prepared(projection)
        }
        let files = ArtifactFiles(directory: workspace)
        var objects: [PreparedArtifact] = []
        var remaining = MessagePresentationLimits.maxFileBytes
        func stage(_ attachment: ReplyAttachment?, blockID: String, kind: String, fallback: String?) -> MessageBlock? {
            guard !Task.isCancelled, objects.count < 8, let attachment, attachment.data.count <= remaining,
                  let fallback, let staged = try? files.prepare(data: attachment.data, format: attachment.format,
                      workspaceID: scope.workspaceID, chatID: scope.chatID, messageID: id,
                      areaID: scope.areaID, projectID: scope.projectID, source: attachment.source,
                      expiresAt: attachment.expiresAt, replacing: attachment.replacing) else { return nil }
            remaining -= attachment.data.count
            objects.append(staged)
            return MessageBlock(id: blockID, kind: kind, fallback: fallback, artifact: staged.record.ref)
        }
        func resolveBlock(_ block: PresentationProposal.Block) -> MessageBlock? {
            guard !Task.isCancelled else { return nil }
            switch block.kind {
            case "table":
                if block.source == nil {
                    guard !plan.trace.restricted, plan.presentationOffer?.sources.isEmpty == true,
                          block.payload?["key"] == nil else { return nil }
                    return MessageBlock.proposedTable(block)
                }
                guard let table = projection.resolveTable(block, render: {
                    $0.sourceBlock(id: $1, key: $2, chinese: $3)
                }), let attachment = projection.tableAttachment(block),
                   table.payload?["sha256"]?.stringValue == ArtifactFormat.digest(attachment.data),
                   let staged = stage(attachment, blockID: block.id, kind: "table", fallback: table.fallback)
                else { return nil }
                return MessageBlock(id: block.id, kind: "table", fallback: table.fallback,
                                    payload: table.payload, artifact: staged.artifact)
            case "chart", "file", "canvas":
                let attachment = ReplyAttachment.resolve(block, plan: plan, projection: projection)
                let fallback = block.source == nil ? block.fallback : projection.fallback(block)
                return stage(attachment, blockID: block.id, kind: block.kind, fallback: fallback)
                    ?? projection.unavailableChart(block)
            default: return projection.resolve(block)
            }
        }
        // Do not merge model prose, code, titles or fallbacks into an
        // independently calculated answer. Malformed proposals cannot mint
        // attachments. All display requests here come from the original user.
        let hostAnswer = projection.verifiedTotal ?? projection.totalUnavailable
        let presentation = hostAnswer == nil ? proposal.materialize(resolveBlock) : nil
        var blocks = presentation?.blocks ?? []
        if issue == .unavailable {
            // Retain the inert artifact for preview. Replace all claims of
            // successful execution, including fallback text on older clients.
            guard let canvas = blocks.first(where: { $0.kind == "canvas" }), let ref = canvas.artifact else {
                return prepared()
            }
            blocks = [MessageBlock(id: canvas.id, kind: "canvas", fallback: answer, artifact: ref),
                      Self.summaryBlock(answer)]
        } else if let hostAnswer {
            answer = hostAnswer
            guard let summary = projection.pinSummary(Self.summaryBlock(answer)) else {
                answer = projection.totalUnavailable ?? answer
                return prepared(projection)
            }
            blocks = [summary]
            let recognized = (1...8).contains(proposal.blocks.count) && proposal.blocks.allSatisfy { block in
                switch block.kind {
                case "markdown": return true
                case "citation": return projection.resolve(block) != nil
                case "chart", "file": return projection.attachment(block) != nil
                default: return false
                }
            }
            if let week = projection.week, proposal.isPlainAnswer {
                let zh = week.request.chinese
                if let chart = stage(week.plot, blockID: "weekly-chart", kind: "chart",
                                     fallback: zh ? "每日阅读时长" : "Daily reading time") {
                    blocks.append(chart)
                }
                if let groups = week.groupedSummary { blocks.append(groups) }
                blocks += week.quotes
                if week.request.forecast {
                    if week.reading.mean != nil,
                       let work = mixedCanvas(claim: claim, plan: plan, table: week.table,
                                              source: week.source, key: week.identity.key),
                       work.format == .canvas, work.source == week.source, work.replacing == nil,
                       let canvas = stage(work, blockID: "weekly-forecast", kind: "canvas",
                                          fallback: zh ? "下周阅读试算" : "Next week’s reading plan") {
                        blocks.append(canvas)
                    } else {
                        let message = week.reading.mean == nil
                            ? (zh ? "请补齐七天的记录后再试算。" : "Complete all seven days to try next week’s plan.")
                            : (zh ? "试算未启用。请单独允许使用本周的汇总数据再试。" :
                               "The forecast is unavailable. Check permission to use this week’s totals for the forecast.")
                        blocks.append(.init(id: "forecast-unavailable", kind: "fallback", fallback: message))
                    }
                }
                if week.request.details,
                   let table = resolveBlock(.init(id: "weekly-table", kind: "table",
                                                  fallback: "Table", source: week.identity.key)) {
                    blocks.append(table)
                }
                blocks += week.explanation
                if let file = stage(week.download, blockID: "weekly-report", kind: "file",
                                    fallback: zh ? "阅读周报.md" : "Weekly reading report.md") {
                    blocks.append(file)
                }
            } else if projection.week == nil, projection.verifiedTotal != nil, proposal.isPlainAnswer || recognized {
                blocks += projection.requestedAttachments(plan).compactMap(resolveBlock)
            }
        } else if proposal.isPlainAnswer, context.requests[id]?.selection?.canvasSummary == nil,
           proposal.text.utf8.elementsEqual(result.output.text.utf8) {
            // A plain answer cannot suggest a path, issue a command, select a
            // source or provide a value. A failed proposal is never repaired
            // by quietly constructing an attachment from its fallback.
            let verified = projection.requestedAttachments(plan).compactMap(resolveBlock)
            if !verified.isEmpty { blocks = [Self.summaryBlock(proposal.text)] + verified }
        }
        let citations = projection.remaining(excluding: blocks)
        guard !blocks.isEmpty || !citations.isEmpty else { return prepared() }
        let rich = blocks.isEmpty ? [Self.summaryBlock(answer)] : blocks
        let extra = citations.prefix(max(0, MessagePresentationLimits.maxBlocks - rich.count))
        let pinned = rich.compactMap(projection.pinInline)
        let all = pinned + extra.compactMap(projection.pinInline)
        guard let combined = MessagePresentation(blocks: all).validated ??
            MessagePresentation(blocks: pinned).validated else { return prepared(projection) }
        let references = combined.blocks.compactMap(\.artifact)
        return prepared(projection, combined.blocks, objects.filter { references.contains($0.record.ref) })
    }

    private static func summaryBlock(_ text: String) -> MessageBlock {
        MessageBlock(id: "summary", kind: "markdown", fallback: text, text: text)
    }

    /// Recheck current grants and object ownership before changing the index.
    /// Publish only the subset with valid leases, atomically with its reply.
    mutating func adoptPresentation(_ prepared: PreparedReply?, claim: ClaimedReply, trace: ContextTrace,
                                    text: String, cards: [MessageBlock]) -> MessagePresentation? {
        let id = claim.run.id
        var adoptedCards = false
        defer {
            if !cards.isEmpty && !adoptedCards {
                context.chatCards[id]?.removeAll { $0.expires == nil }
            }
        }
        guard ChatProjection.available, context.mail[id] == nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let snapshots = snapshotReply(claim, text: text)
        let current = prepared?.projection?.isCurrent(claim: claim, trace: trace, state: self) == true
        let blocks = current ? prepared?.blocks ?? [] : []
        if blocks.isEmpty, cards.isEmpty { return snapshots }
        var body = blocks.isEmpty ? [Self.summaryBlock(text)] : blocks
        // Snapshot references are already indexed under the user's message.
        // Only newly staged, host-owned objects enter the artifact index.
        guard let presentation = MessagePresentation(blocks: body).validated else { return snapshots }
        let refs = presentation.blocks.compactMap(\.artifact)
        if !refs.isEmpty {
            guard let prepared, current, refs.count == prepared.objects.count,
                  let chat = app.chats.first(where: { $0.id == claim.chatID }),
                  let scope = try? resolve(chat) else { return nil }
            var index = artifacts
            var unavailable = [ArtifactRef]()
            for object in prepared.objects {
                let record = object.record
                guard refs.contains(record.ref), record.workspaceID == scope.workspaceID,
                      record.chatID == scope.chatID, record.messageID == id,
                      record.areaID == scope.areaID, record.projectID == scope.projectID else { return nil }
                if record.format == .canvas, let week = prepared.projection?.week {
                    guard record.source == week.source, let request = context.requests[id],
                          hasReportCanvasInput(request) else {
                        unavailable.append(record.ref)
                        continue
                    }
                }
                do {
                    try object.insert(into: &index)
                } catch {
                    // A missing or expired blob cannot publish a locator. Keep
                    // other independently verified files in the same commit.
                    unavailable.append(record.ref)
                }
            }
            if !unavailable.isEmpty {
                if refs.count == 1, snapshots == nil, cards.isEmpty,
                   body.allSatisfy({ $0.kind == "markdown" || $0.kind == "canvas" }) { return nil }
                body = body.map { block in
                    guard let ref = block.artifact, unavailable.contains(ref) else { return block }
                    let chinese = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                    return MessageBlock(id: block.id, kind: "fallback",
                                        fallback: chinese ? "此内容已不可用。" : "This item is unavailable.")
                }
                guard MessagePresentation(blocks: body).validated != nil else { return snapshots }
            }
            artifacts = index
        }
        let photos = snapshots?.blocks.filter { $0.kind == "gallery" } ?? []
        guard let combined = ReplyComposition.merge(body, photos: photos, cards: cards) else { return presentation }
        adoptedCards = cards.allSatisfy { combined.blocks.contains($0) }
        return combined
    }
}
