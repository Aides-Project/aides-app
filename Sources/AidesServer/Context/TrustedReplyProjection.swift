import AidesCore
import AidesExecution
import Foundation

/// One prepared reply, owned by one attempt. The only input data are the
/// fitted host blocks, never model prose or reconstructed tool calls.
struct TrustedReplyProjection: Sendable {
    private struct Source: Sendable {
        let identity: ChatSourceIdentity
        var key: String { identity.key }
        var location: SourceLocation { identity.location }
        let table: VerifiedReplyTable?
        let origin: ArtifactSource?
    }

    private let owner: AttemptToken
    private let chinese: Bool
    private let exportRequested: Bool
    private let requestedSourceChart: String?
    private let offer: PresentationOffer?
    private var sources = [Source]()
    private var photoDigest: String?
    private var canvasInput: CanvasInputGrant?
    private var incompleteTable = false
    private var totalSource: ChatSourceIdentity?
    private(set) var week: WeeklyReply?
    private(set) var verifiedTotal: String?
    private(set) var totalUnavailable: String?


    init(claim: ClaimedReply, plan: ContextPlan, state: ServerState) {
        owner = claim.owner
        offer = plan.presentationOffer
        chinese = plan.presentationOffer?.chinese ??
            (plan.input.currentMessage.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil)
        exportRequested = plan.presentationOffer?.kinds.contains("file") == true &&
            PresentationSelection.requestsFile(plan.input.currentMessage.text)
        if plan.presentationOffer?.kinds.contains("chart") == true, plan.coverage.missing == 0,
           let intent = PresentationSelection.intent(in: plan.input.currentMessage.text) {
            requestedSourceChart = BuiltinVisualizationSkill.geography(in: intent)
                ?? BuiltinVisualizationSkill.observations(in: intent)
        } else {
            requestedSourceChart = nil
        }
        guard plan.purpose == .reply, !plan.dependencies.mail, state.matchesReplyPhotos(claim, plan),
              plan.dependencies.taskID == owner.taskID, plan.dependencies.attemptID == owner.attemptID,
              let request = state.context.requests[owner.taskID], request.origin == claim.origin,
              request.scope.chatID == claim.chatID, request.attemptID == owner.attemptID,
              let basis = request.basis, let turn = request.turnIdentity, turn.taskID == owner.taskID,
              turn.workspaceID == owner.workspaceID,
              let chat = state.app.chats.first(where: { $0.id == turn.chatID && $0.archivedAt == nil }),
              let scope = try? state.resolve(chat), request.accepts(scope),
              let question = chat.messages.first(where: { $0.id == claim.origin }),
              question.role == .user, question.text.utf8.elementsEqual(plan.input.currentMessage.text.utf8),
              (try? claim.index(in: state)) != nil, state.context.mail[owner.taskID] == nil,
              !Task.isCancelled else { return }
        photoDigest = basis.attachmentDigest
        if let grant = plan.canvasInput, grant.matches(request.selection), state.hasCanvasInput(request) {
            canvasInput = grant
        }
        let sum = request.selection?.canvasSummary == nil && request.projectWork == nil &&
            plan.dependencies.canvasRevision == nil && plan.canvasInput == nil &&
            (plan.presentationOffer != nil || plan.checksPlainTotal)
            ? VerifiedCSVSum.request(question.text) : nil
        let weekly = offer?.expectsJSON == false && plan.canvasInput == nil && plan.dependencies.canvasRevision == nil
            ? WeeklyReplyRequest(question.text) : nil
        var quotes = [MessageBlock]()
        let input = Dictionary(grouping: plan.input.blocks, by: \.citation)
        let unique = Dictionary(grouping: plan.trace.sources, by: \.id)
        var documents = [UUID: VerifiedReplyTable]()
        var checked = Set<UUID>()
        for item in plan.trace.sources where item.kind == .reference && sources.count < 32 {
            let key = item.id
            guard unique[key]?.count == 1, input[key]?.count == 1,
                  key.hasPrefix("R"), (2...8).contains(key.utf8.count),
                  key.utf8.dropFirst().allSatisfy({ (48...57).contains($0) }),
                  let block = input[key]?.first, block.kind == .reference,
                  let uses = plan.dependencies.blocks[key], uses.count == 1, let use = uses.first else { continue }
            let location = item.location
            var table: VerifiedReplyTable?
            var origin: ArtifactSource?
            let offered = offer?.sources.contains(key) == true &&
                (weekly != nil || exportRequested || offer?.kinds.contains("chart") == true || offer?.kinds.contains("table") == true ||
                 (canvasInput?.key == key && offer?.kinds.contains("canvas") == true))
            switch use {
            case let .document(id, version, mode):
                guard location.id == id, location.version == version, mode != .directory else { continue }
                if offered || sum != nil, mode == .full, request.selection?.documents.contains(id) == true {
                    guard let doc = state.displayDocument(request, location: location, csvOnly: false) else {
                        incompleteTable = true
                        continue
                    }
                    if doc.name.lowercased().hasSuffix(".csv") {
                        if checked.insert(id).inserted {
                            totalUnavailable = sum?.unavailable
                            if let grant = canvasInput, grant.key == key {
                                documents[id] = grant.table(for: doc)
                            } else if plan.canvasInput == nil {
                                documents[id] = Self.selectedText(doc, plan: plan, input: input)
                                    .flatMap(VerifiedReplyTable.init(csv:))
                            }
                        }
                        table = documents[id]
                        if table != nil { origin = .document(documentID: id, version: version) }
                        else { incompleteTable = true }
                    } else if weekly?.excerpt == true, quotes.isEmpty, doc.name.lowercased().hasSuffix(".md"),
                              Self.selectedText(doc, plan: plan, input: input) != nil,
                              let quoted = WeeklyReply.quote(in: block.text,
                                  identity: .init(turn: turn, key: key, location: location)) {
                        quotes = [quoted, citation(key, id: "excerpt-citation")]
                    }
                }
            case let .operation(target, revision):
                guard location.id == target.id, location.version == target.version,
                      location.position.hasPrefix("operation/\(target.position)/\(revision ?? -1)/") else { continue }
                if offered, let identifier = state.displayOperation(request, location: location),
                   block.text.utf8.count <= 8192, location.position.hasSuffix("/" + LocalImport.digest(Data(block.text.utf8))),
                   let result = try? ComponentJSONDocument.decode(Data(block.text.utf8), path: "verified-operation"),
                   result["revision"]?.intValue == revision {
                    table = VerifiedReplyTable(storage: result)
                    origin = identifier
                }
            case let .workspace(locator):
                guard location == locator.location, (try? state.validateWorkspaceSource(locator, for: request)) != nil
                else { continue }
            case let .selectedMessage(id):
                guard id == location.id, basis.reference != nil else { continue }
            case let .skill(id, version, .supplement(name)):
                guard location == SourceLocation(id,version:version,position:name) else { continue }
            default: continue // Includes private and one-turn record references.
            }
            let identity = ChatSourceIdentity(turn: turn, key: key, location: location)
            sources.append(Source(identity: identity, table: table, origin: origin))
        }
        if let weekly {
            totalUnavailable = weekly.unavailable
            let entries = sources.filter { item in
                if case .document = item.origin { return item.table != nil }
                return false
            }
            guard !incompleteTable, let first = entries.first, let origin = first.origin,
                  entries.allSatisfy({ $0.origin == origin }), let table = first.table,
                  let reading = table.weeklyReading, let summary = table.weeklySummary(chinese: weekly.chinese)
            else { return }
            totalSource = first.identity
            verifiedTotal = summary
            week = WeeklyReply(request: weekly, identity: first.identity, source: origin,
                               table: table, reading: reading, quotes: quotes)
            return
        }
        // Calculation and display use exactly the same digest-checked rows.
        // Never combine documents, partial evidence, or a second tool result.
        if let sum, totalUnavailable != nil, let source = singleTable(in: plan),
           case .document = source.origin, let table = source.table,
           request.selection?.documents.contains(source.location.id) == true {
            verifiedTotal = sum.answer(table)
            totalSource = source.identity
        }
    }

    /// The table may be accompanied by notes, citations, or other evidence.
    /// Never guess which of multiple tables a plain answer was referring to.
    private func singleTable(in plan: ContextPlan) -> Source? {
        let tables = sources.filter { $0.table != nil }
        guard !incompleteTable, plan.coverage.missing == 0,
              let first = tables.first, let origin = first.origin,
              tables.allSatisfy({ $0.origin == origin }),
              Set(sources.map(\.key)) == Set(plan.trace.sources.filter { $0.kind == .reference }.map(\.id))
        else { return nil }
        return first
    }

    func pinSummary(_ block: MessageBlock) -> MessageBlock? {
        guard verifiedTotal != nil else { return block }
        return totalSource?.pin(block)
    }

    /// Passage.parse retains 10% overlap. Join only full passages seen by
    /// this call. Any gap, altered boundary or trimmed suffix fails the
    /// immutable document digest; there is no second read to fill it in.
    private static func selectedText(_ doc: LibraryDocument, plan: ContextPlan,
                                      input: [String: [ContextBlock]]) -> String? {
        let use = SourceUse.document(doc.id, doc.version, .full)
        var pieces = [String]()
        for item in plan.trace.sources where item.kind == .reference && item.location.id == doc.id {
            guard plan.dependencies.blocks[item.id] == [use] else { continue }
            guard item.location.version == doc.version, input[item.id]?.count == 1,
                  let part = input[item.id]?.first, part.kind == .reference,
                  item.location.position.hasSuffix(" · " + String(pieces.count + 1)) else { return nil }
            pieces.append(part.text)
        }
        guard let tail = pieces.last, pieces.count <= 32 else { return nil }
        var text = ""
        for piece in pieces.dropLast() {
            guard piece.count == 1500 || piece.count == 600 else { return nil }
            text += piece.dropLast(piece.count / 10)
        }
        text += tail
        guard LocalImport.digest(Data(text.utf8)) == doc.digest else { return nil }
        return text
    }

    /// The outer caller also runs DispatchPolicy.validate against the current
    /// snapshot. Recheck the identity of each projected artifact at adoption.
    func isCurrent(claim: ClaimedReply, trace: ContextTrace, state: ServerState) -> Bool {
        guard owner == claim.owner, (try? claim.index(in: state)) != nil, !Task.isCancelled,
              state.context.mail[owner.taskID] == nil else { return false }
        if let photoDigest {
            guard let pending = state.pendingChatAttachments?[owner.taskID],
                  (try? TaskBasis.fingerprint(pending)) == photoDigest,
                  trace.attachmentLabels?.count == pending.files.count else { return false }
        } else if state.pendingChatAttachments?[owner.taskID] != nil || trace.attachmentLabels?.isEmpty == false {
            return false
        }
        if sources.isEmpty { return true }
        guard let request = state.context.requests[owner.taskID],
              request.attemptID == owner.attemptID, request.origin == claim.origin,
              request.scope.chatID == claim.chatID, (try? state.requirePairedDevice(request.deviceID)) != nil
        else { return false }
        if let canvasInput, !canvasInput.matches(request.selection) || !state.hasCanvasInput(request) { return false }
        for source in sources {
            let current = trace.sources.filter { $0.id == source.key }
            guard source.identity.turn == request.turnIdentity, current.count == 1, current.first?.kind == .reference,
                  current.first?.location == source.location else { return false }
            switch source.origin {
            case .document:
                guard state.displayDocument(request, location: source.location) != nil else { return false }
            case .component:
                guard state.displayOperation(request, location: source.location) == source.origin else { return false }
            case nil: break
            default: return false
            }
        }
        return true
    }

    private func citation(_ key: String, id: String) -> MessageBlock {
        MessageBlock(id: id, kind: "citation", fallback: chinese ? "查看来源" : "View source",
                     payload: .object(["key": .string(key)]))
    }

    private func allowed(_ block: PresentationProposal.Block) -> Source? {
        guard let key = block.source, offer?.sources.contains(key) == true,
              offer?.kinds.contains(block.kind) == true else { return nil }
        return sources.first { $0.key == key }
    }

    func resolve(_ block: PresentationProposal.Block) -> MessageBlock? {
        guard block.kind == "citation", let source = allowed(block) else { return nil }
        return citation(source.key, id: block.id)
    }

    /// The model can only place a table, never supply a value or row ID.
    /// The host renderer is intentionally given no access to other sources.
    func resolveTable(_ block: PresentationProposal.Block,
                      render: (VerifiedReplyTable, String, String, Bool) -> MessageBlock?) -> MessageBlock? {
        guard block.kind == "table", block.payload == nil, block.text == nil,
              canvasInput == nil, let item = allowed(block), let table = item.table, item.origin != nil,
              let result = render(table, block.id, item.key, chinese),
              result.id == block.id, result.kind == "table", result.payload?["key"]?.stringValue == item.key,
              result.artifact == nil, result.text == nil else { return nil }
        return result
    }

    func tableAttachment(_ block: PresentationProposal.Block) -> ReplyAttachment? {
        guard block.kind == "table", canvasInput == nil,
              let item = allowed(block), let source = item.origin, let table = item.table else { return nil }
        return .init(data: table.csv, format: .csv, source: source)
    }

    /// Pin the final inline value only after the proposal identity has been
    /// checked. Generated tables cannot attach their own source key.
    func pinInline(_ block: MessageBlock) -> MessageBlock? {
        guard block.kind == "table" || block.kind == "citation",
              let key = block.payload?["key"]?.stringValue else { return block }
        return sources.first { $0.key == key }?.identity.pin(block)
    }

    func remaining(excluding blocks: [MessageBlock]) -> [MessageBlock] {
        let used = Set(blocks.compactMap { $0.kind == "citation" ? $0.payload?["key"]?.stringValue : nil })
        return sources.enumerated().compactMap { index, item in
            used.contains(item.key) ? nil : citation(item.key, id: "source-\(index + 1)")
        }
    }

    /// A plain-text answer can still carry a requested chart or export.
    /// Never inspect the reply for instructions. Require one complete source,
    /// no unresolved lookups and the same per-turn negotiation as a proposal.
    func requestedAttachments(_ plan: ContextPlan) -> [PresentationProposal.Block] {
        guard canvasInput == nil, plan.canvasInput == nil, let offer, plan.presentationOffer?.header == offer.header,
              let item = singleTable(in: plan), let origin = item.origin,
              Set(sources.map(\.key)) == offer.sources else { return [] }
        var requests = [PresentationProposal.Block]()
        if offer.kinds.contains("chart") {
            let question = plan.input.currentMessage.text.lowercased()
            let names = [
                ("line", #"折线图|趋势图|\b(?:line|trend) (?:chart|graph|plot)\b"#),
                ("area", #"面积图|\barea (?:chart|graph|plot)\b"#),
                ("bar", #"柱状图|柱形图|条形图|\b(?:bar|column) (?:chart|graph|plot)\b"#),
                ("pie", #"饼图|饼状图|\bpie chart\b"#),
                ("donut", #"环形图|\b(?:donut|doughnut) chart\b"#)
            ]
            var charts = names.filter { question.range(of: $0.1, options: .regularExpression) != nil }.map { $0.0 }
            if let requestedSourceChart, case .document = origin { charts.append(requestedSourceChart) }
            if charts.count == 1, let kind = charts.first {
                requests.append(.init(id: "source-chart", kind: "chart", fallback: "Chart",
                                     payload: .object(["kind": .string(kind)]), source: item.key))
            }
        }
        if offer.kinds.contains("table") {
            requests.append(.init(id: "source-table", kind: "table", fallback: "Table", source: item.key))
        }
        if exportRequested {
            requests.append(.init(id: "source-file", kind: "file", fallback: "CSV", source: item.key))
        }
        return requests
    }

    func fallback(_ block: PresentationProposal.Block) -> String? {
        guard allowed(block)?.table != nil else { return nil }
        switch block.kind {
        case "canvas": return chinese ? "汇总数据画布" : "Summary canvas"
        case "chart":
            switch block.payload?["kind"]?.stringValue {
            case "map": return chinese ? "所选 CSV 中的地点（离线地图）" : "Offline map of places in the selected CSV"
            case "route": return chinese ? "按所选 CSV 行序连线，仅作示意。" : "Offline route in CSV order, for illustration only."
            default: return chinese ? "来源图表" : "Chart from source"
            }
        case "file": return chinese ? "数据.csv" : "Data.csv"
        default: return nil
        }
    }

    func unavailableChart(_ block: PresentationProposal.Block) -> MessageBlock? {
        guard block.kind == "chart", let kind = block.payload?["kind"]?.stringValue,
              block.source != nil || requestedSourceChart != nil else { return nil }
        let message: String
        if kind == "map" || kind == "route" {
            message = chinese
                ? "无法绘制离线地图。请核对所选 CSV 的地点名称、纬度和经度列，每条路线至少需要两个地点。"
                : "Offline map unavailable. Check the label, latitude and longitude columns of the selected CSV. Each route needs at least two stops."
        } else if ["timeline", "gantt", "calendarHeatmap"].contains(kind) {
            message = chinese
                ? "无法核实排期。请检查所选 CSV 的开始时间和时区偏移、任务名称和结束时间。日历热力图还需要数值。"
                : "Check the selected CSV for start times with offsets, task labels and interval ends. Calendar heatmaps need a numeric value for each timestamp."
        } else {
            guard VerifiedReplyTable.analysisKinds.contains(kind) else { return nil }
            message = chinese
                ? "无法核实样本。请在所选 CSV 中提供完整的数值列，散点图需指定两列。"
                : "Check the selected CSV for complete numeric samples. A scatter plot needs two distinct numeric columns."
        }
        return MessageBlock(id: block.id, kind: "chart", fallback: message)
    }

    func attachment(_ block: PresentationProposal.Block) -> ReplyAttachment? {
        guard !Task.isCancelled, let item = allowed(block), let source = item.origin,
              let table = item.table else { return nil }
        switch block.kind {
        case "canvas":
            return canvasInput?.attachment(block, source: source, table: table, chinese: chinese)
        case "file":
            guard canvasInput == nil, exportRequested, block.payload == nil else { return nil }
            return ReplyAttachment(data: table.csv, format: .csv, source: source)
        case "chart":
            guard canvasInput == nil, let request = block.payload else { return nil }
            guard let kind = request["kind"]?.stringValue else { return nil }
            if requestedSourceChart != nil || kind == "map" || kind == "route" ||
                VerifiedReplyTable.analysisKinds.contains(kind) {
                // No storage results, inferred locations or substituted chart types.
                guard case .document = source, kind == requestedSourceChart else { return nil }
            }
            guard let value = table.chart(request),
                  let chart = try? ChatChart(value), !chart.sample,
                  let bytes = try? JSONEncoder().encode(chart) else { return nil }
            return ReplyAttachment(data: bytes, format: .chart, source: source)
        default: return nil
        }
    }
}

extension ServerState {
    /// Metadata only. Byte authority comes from the fitted digest-checked
    /// passage and a new validation of the source just before the commit.
    func displayDocument(_ request: ContextRequest, location: SourceLocation, csvOnly: Bool = true) -> LibraryDocument? {
        guard let basis = request.basis, request.selection?.documents.contains(location.id) == true,
              (try? request.validateFormat()) != nil, (try? requirePairedDevice(request.deviceID)) != nil,
              let chat = app.chats.first(where: { $0.id == request.scope.chatID && $0.archivedAt == nil }),
              let scope = try? resolve(chat), request.accepts(scope) else { return nil }
        let local = basis.target.provider.isLocal
        var match: LibraryDocument?
        for binding in bindings ?? [] where binding.kind == .connector && binding.area == request.scope.areaID {
            if let choice = request.selection?.scopedCanvasSummary, choice.bindingID != binding.id { continue }
            if let choice = request.selection?.reportCanvas, choice.documentID == location.id,
               choice.bindingID != binding.id || choice.version != location.version { continue }
            guard componentsAllowed(binding), bindingInTime(binding.id),
                  basis.epoch(for: binding) == componentEpoch(binding),
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == request.scope.projectID }),
                  local || (binding.eligible && request.selection?.approved.contains(location.id) == true),
                  let package = installed?[binding.component], basis.allows(binding, package: package),
                  let doc = contextDocuments(binding, local: local).first(where: { $0.id == location.id }),
                  doc.version == location.version, !csvOnly || doc.name.lowercased().hasSuffix(".csv"), basis.allows(doc)
            else { continue }
            // A generic document selection does not disambiguate between
            // connectors. A file must never silently switch to another one.
            guard match == nil else { return nil }
            match = doc
        }
        return match
    }

    /// The operation location contains the revision and digest assigned by
    /// TurnSession after a gateway read. Bind its identity to this task. Do
    /// not extend the lifetime of preview receipts or store query parameters.
    func displayOperation(_ request: ContextRequest, location: SourceLocation) -> ArtifactSource? {
        let parts = location.position.split(separator: "/", omittingEmptySubsequences: false)
        guard let basis = request.basis, basis.agentVersion == 1,
              parts.count == 4, parts[0] == "operation", parts[3].count == 64,
              let revision = Int(parts[2]), revision >= 0,
              let grant = try? ChatCardRecord.Authority(state: self, request: request, source: location,
                                                         operation: String(parts[1])),
              let installation = grant.package.installation, grant.operation.revision == revision,
              grant.execution["adapter"] == .string("storage"),
              ["list", "summary"].contains(grant.execution["action"]?.stringValue ?? ""),
              grant.operation.effects == "read", !grant.operation.mutatingAction,
              !grant.operation.privateTurn,
              let digest = try? TaskBasis.fingerprint([request.taskID.uuidString, TaskBasis.fingerprint(location)]),
              let id = try? OperationGateway.operationID(digest) else { return nil }
        return .component(installationID: installation, bindingID: grant.binding.id, operationID: id)
    }

    func canDisplayDocumentArtifact(documentID: UUID, version: Int, task: UUID, device: UUID) -> Bool {
        guard (try? requirePairedDevice(device)) != nil, context.mail[task] == nil,
              let request = context.requests[task], let sources = context.traces[task]?.sources else { return false }
        return sources.contains { source in
            guard source.kind == .reference, source.location.id == documentID, source.location.version == version,
                  matchesReplyPin(request, citation: source),
                  let target = try? citation(task, key: source.id), case .document = target else { return false }
            return displayDocument(request, location: source.location) != nil
        }
    }

    func canDisplayComponentArtifact(installationID: UUID, bindingID: UUID, operationID: UUID,
                                     task: UUID, device: UUID) -> Bool {
        guard (try? requirePairedDevice(device)) != nil, context.mail[task] == nil,
              let request = context.requests[task], let sources = context.traces[task]?.sources else { return false }
        let expected = ArtifactSource.component(installationID: installationID, bindingID: bindingID,
                                                operationID: operationID)
        return sources.contains { source in
            source.kind == .reference && source.location.id == bindingID &&
            matchesReplyPin(request, citation: source) &&
            (try? citation(task, key: source.id)) != nil &&
            displayOperation(request, location: source.location) == expected
        }
    }
}
