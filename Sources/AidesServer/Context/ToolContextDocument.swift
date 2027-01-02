import AidesCore
import AidesExecution
import Foundation

/// A view of the optional, checked results of one live attempt. The authoritative
/// originals stay in TurnSession.items and all of their receipts stay in checked.
/// No handles, pages or generated text enter a checkpoint, note or subsequent run.
struct ToolContextDocument: Sendable {
    fileprivate struct Entry: Hashable, Sendable {
        let task: UUID
        let attempt: UUID
        let model: UUID
        let preference: Int
        let steering: String?
        let point: VerifiedEvidence.Point
        let receipts: [String]
        let operation: String
        let use: SourceUse
        let upstream: Set<SourceUse>
    }

    fileprivate struct Fold: Sendable {
        let text: String
        let sources: Sources
    }

    /// Union over the exact, retained dependency set of every page and the
    /// summarization call. A summary about A might also mention B.
    fileprivate struct Sources: Sendable {
        var uses = Set<SourceUse>()
        var fragments = [WorkingDocument.Fragment]()

        mutating func include(_ dependencies: PlanDependencies) {
            uses.formUnion(dependencies.uses)
            func add(_ fragment: WorkingDocument.Fragment) {
                if !fragments.contains(fragment) { fragments.append(fragment) }
            }
            dependencies.document?.fragments.values.forEach(add)
            for originals in dependencies.toolDocumentSources.values { originals.forEach(add) }
        }

        func bind(_ key: String, to dependencies: inout PlanDependencies) {
            dependencies.blocks[key] = uses
            if !fragments.isEmpty { dependencies.toolDocumentSources[key] = fragments }
        }
    }

    fileprivate struct Page: Sendable {
        let entry: Entry
        let range: Range<Int>
        let total: Int
        let citation: String
        let digest: String
        let prefix: Fold?

        func retained(in input: ModelContext, dependencies: PlanDependencies) -> Bool {
            let blocks = input.blocks.filter { $0.citation == citation }
            guard blocks.count == 1, let block = blocks.first, block.kind == .progress,
                  let uses = dependencies.blocks[citation], uses.contains(entry.use),
                  entry.upstream.isSubset(of: uses), DocumentFrame.digest(block.text) == digest
            else { return false }
            guard let prefix else { return range.lowerBound == 0 }
            let key = "prefix-" + citation
            let notes = input.blocks.filter { $0.citation == key }
            return notes.count == 1 && notes[0].kind == .progress &&
                notes[0].text.utf8.elementsEqual(prefix.text.utf8) &&
                dependencies.blocks[key] == prefix.sources.uses &&
                (dependencies.toolDocumentSources[key] ?? []) == prefix.sources.fragments
        }
    }

    /// No model memory is presumed. To summarize across requests, the
    /// preceding pages' note has to travel with the very next original.
    fileprivate struct Request: Sendable {
        let entry: Entry
        let offset: Int
        var prefix: Fold?
    }

    // Byte ranges of actually delivered pages, never a grant to read more.
    // This is attempt-local navigation. It cannot prove a valid compression.
    fileprivate var opened = [(entry: Entry, bytes: IndexSet)]()

    mutating func acknowledge(_ input: ModelContext, dependencies: PlanDependencies) {
        guard let page, let block = input.blocks.first(where: { $0.citation == page.citation }),
              block.kind == .progress, page.range.count == block.text.utf8.count,
              DocumentFrame.digest(block.text) == page.digest,
              let uses = dependencies.blocks[page.citation], uses.contains(page.entry.use),
              page.entry.upstream.isSubset(of: uses) else { return }
        var bytes = IndexSet()
        if let i = opened.firstIndex(where: { $0.entry == page.entry }) { bytes = opened.remove(at: i).bytes }
        bytes.insert(integersIn: page.range)
        opened.append((page.entry, bytes))
    }

    fileprivate var folds = [Entry: Fold]()
    fileprivate var next: Request?
    fileprivate var offered = [String: Entry]()
    fileprivate var page: Page?
    fileprivate var guide = ""
    var foldedLocations: Set<SourceLocation> { Set(folds.keys.map(\.point.location)) }
    var reading: Bool { next != nil || page != nil }
    var pending: Bool { next != nil }
    var completePage: Bool { page.map { $0.range.upperBound == $0.total } ?? false }

    static func guide(count: Int) -> String {
        guard count > 0 else { return "" }
        let ids = count == 1 ? "g1" : "g1…g\(count)"
        return "Tool results \(ids). Read by UTF-8 offset. For a multi-page summary, include summary of the prefix with each read at the next offset. Compress on the last page. Restore undoes the fold."
    }

    /// Compare the page handed to the model with the pre-meter projection.
    /// Ignore dynamic usage instructions and elapsed time. No original
    /// bytes, handle, or draft summary need to be stored with a call.
    static func witness(_ input: ModelContext) -> String {
        let pages = input.blocks.filter {
            $0.citation.hasPrefix("read-g") || $0.citation.hasPrefix("prefix-read-g")
        }
        let stamps = pages.flatMap { block in
            [block.kind.rawValue, block.citation, block.label, block.text].map(DocumentFrame.digest)
        }
        return DocumentFrame.digest(stamps.joined())
    }

    fileprivate static func handle(_ index: Int) -> String { "g\(index + 1)" }

    /// Workspace projections can join several reads. Use only the host's
    /// retained byte ranges, never a name, marker, or offset from a prompt.
    static func workspaceReceipts(_ item: ContextItem, spans: [Range<Int>],
                                  reads: [VerifiedEvidence.Read]) -> [String]? {
        guard !spans.isEmpty else { return nil }
        let gap = "\n[…]\n"
        var end: Int?
        var cursor = 0
        var receipts = [String]()
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard !span.isEmpty, span.lowerBound >= (end ?? 0) else { return nil }
            if let end, end < span.lowerBound {
                guard item.text.utf8.dropFirst(cursor).starts(with: gap.utf8) else { return nil }
                cursor += gap.utf8.count
            }
            guard span.count <= item.text.utf8.count - cursor,
                  let text = try? TurnReadingPages.bytes(item.text, in: cursor..<(cursor + span.count)) else { return nil }
            let point = VerifiedEvidence.Point(item.source, text)
            guard let proof = reads.first(where: {
                $0.operation == .read_workspace && $0.target == item.source && $0.workspaceStart == span.lowerBound &&
                    ($0.outcome == .partial || $0.outcome == .expanded) && $0.points == [point]
            }) else { return nil }
            receipts.append(proof.fingerprint)
            cursor += span.count
            end = span.upperBound
        }
        return cursor == item.text.utf8.count ? receipts : nil
    }

    /// Find a page the actual recipient can accept. Split only at UTF-8
    /// scalar boundaries, including when one grapheme spans several frames.
    static func page(in text: String, from offset: Int,
                     fits: (Range<Int>, String) throws -> Bool) throws -> Range<Int>? {
        let utf8 = text.utf8
        guard offset >= 0, offset < utf8.count,
              utf8[utf8.index(utf8.startIndex, offsetBy: offset)] & 0xc0 != 0x80
        else { throw LookupFailure.invalidResponse }
        let full = offset..<utf8.count
        if try fits(full, TurnReadingPages.bytes(text, in: full)) { return full }
        var low = offset, high = utf8.count
        while low < high {
            var end = low + (high - low + 1) / 2
            while end < high && utf8[utf8.index(utf8.startIndex, offsetBy: end)] & 0xc0 == 0x80 {
                end += 1
            }
            let range = offset..<end
            if try fits(range, TurnReadingPages.bytes(text, in: range)) {
                low = end
            } else {
                high = end - 1
                while high > low && utf8[utf8.index(utf8.startIndex, offsetBy: high)] & 0xc0 == 0x80 {
                    high -= 1
                }
            }
        }
        return low > offset ? offset..<low : nil
    }
}

extension TurnSession {
    /// A directory hit, a failed or absent result, and the status of a
    /// write are not optional material. Never substitute for an approval.
    private func toolEntries() throws -> [(item: ContextItem, entry: ToolContextDocument.Entry)] {
        guard request.recordsDocument, let attempt = request.attemptID,
              mailSources.isEmpty, serviceReceipt == nil else { return [] }
        var reads = [VerifiedEvidence.Point: VerifiedEvidence.Read]()
        for read in checked where [.hit, .partial, .expanded].contains(read.outcome) {
            switch read.operation {
            case .read_resource, .search_resources, .read_history, .search_history, .search_memory,
                 .read_operation, .query_records, .read_workspace:
                for point in read.points { reads[point] = read }
            default: continue
            }
        }
        guard !reads.isEmpty else { return [] }
        let stamp = try request.steering.editStamp()
        return try items.compactMap { item in
            guard !item.required, !item.text.isEmpty, !item.localOnly || local,
                  item.kind == .reference || item.kind == .history || item.kind == .memory,
                  !isReviewableTool(item.source), request.scope.path.contains(item.scope),
                  (item.expires ?? .distantFuture) > .now else { return nil }
            let point = VerifiedEvidence.Point(item.source, item.text)
            let receipts: [String]
            let operation: String
            if let source = item.source.workspaceSource, !toolSpans(source).isEmpty {
                guard let proof = ToolContextDocument.workspaceReceipts(item, spans: toolSpans(source), reads: checked)
                else { return nil }
                receipts = proof
                operation = Lookup.Operation.read_workspace.rawValue
            } else if let read = reads[point] {
                receipts = [read.fingerprint]
                operation = read.operation.rawValue
            } else { return nil }
            guard HistoryClassification.level(item.text) == .ordinary else { return nil }
            let use = try dependency(of: item)
            guard consulted.contains(use) else { return nil }
            if case let .operation(target, revision) = use {
                guard let read = reads[point], read.operation == .read_operation, read.target == target,
                      let op = try? catalog.operation(target), revision == op.revision,
                      !op.privateTurn, !op.mutatingAction, !DictionaryChat.matches(op.descriptor["execution"])
                else { return nil }
            }
            // In particular, recheck list predicates revoked by a steering update.
            _ = try modelContent(item, planning: true)
            return (item, .init(task: request.taskID, attempt: attempt, model: request.modelID,
                preference: request.preferenceRevision, steering: stamp,
                point: point, receipts: receipts, operation: operation, use: use,
                upstream: compositeDependencies(for: item.source)))
        }
    }

    func toolDocumentHandles() throws -> [String] {
        try toolEntries().indices.map(ToolContextDocument.handle)
    }

    func toolDocumentContent(_ item: ContextItem) throws -> (text: String, uses: Set<SourceUse>)? {
        guard !item.required, toolDocument.folds.keys.contains(where: { $0.point.location == item.source }),
              let current = try toolEntries().first(where: {
                  $0.item.kind == item.kind && $0.item.source == item.source &&
                      $0.item.text.utf8.elementsEqual(item.text.utf8)
              }), let fold = toolDocument.folds[current.entry] else { return nil }
        return (fold.text, fold.sources.uses)
    }

    func isFoldedTool(_ location: SourceLocation) -> Bool {
        guard !toolDocument.folds.isEmpty, let item = items.first(where: { $0.source == location }) else { return false }
        return (try? toolDocumentContent(item)) != nil
    }

    func removeFoldedTools(from candidates: inout [ContextItem]) throws {
        guard !toolDocument.folds.isEmpty else { return }
        let hidden = try Set(toolEntries().compactMap { toolDocument.folds[$0.entry] == nil ? nil : $0.entry.point })
        candidates.removeAll { item in
            !item.required && [.reference, .history, .memory].contains(item.kind) &&
                hidden.contains(.init(item.source, item.text))
        }
    }

    private func foldedBlock(_ handle: String, text: String) -> ContextBlock {
        ContextBlock(.progress, citation: "fold-" + handle,
            label: "Model summary of \(handle) · untrusted, not evidence.", text: text)
    }

    func appendFoldedTools(to blocks: inout [ContextBlock], scores: inout [(String, Int)],
                           dependencies: inout PlanDependencies) throws {
        guard !toolDocument.folds.isEmpty else { return }
        for (index, row) in try toolEntries().enumerated() {
            guard let fold = toolDocument.folds[row.entry] else { continue }
            let block = foldedBlock(ToolContextDocument.handle(index), text: fold.text)
            blocks.append(block)
            scores.append((block.citation, row.item.score))
            fold.sources.bind(block.citation, to: &dependencies)
        }
    }

    /// Called only after checking the strict management envelope and its
    /// per-frame version. Rebind the ordinal to this exact checked result.
    mutating func manageToolDocument(_ id: String, action: String, offset: Int = 0, summary: String? = nil,
                                     input: ModelContext, dependencies: PlanDependencies) throws {
        guard let entry = toolDocument.offered[id], !toolDocument.guide.isEmpty,
              input.applicationInstructions.contains(toolDocument.guide),
              input.currentMessage.sourceMessageID == request.origin,
              input.currentMessage.text.utf8.elementsEqual(base.currentMessage.text.utf8),
              input.preference == nil || input.preference?.revision == request.preferenceRevision,
              request.steering.entries.map(\.text).map(DocumentFrame.digest) == input.userUpdates.map(DocumentFrame.digest),
              dependencies.taskID == request.taskID, dependencies.attemptID == request.attemptID,
              dependencies.scopeRevision == request.scope.revision, dependencies.local == local,
              dependencies.uses.contains(entry.use), entry.upstream.isSubset(of: dependencies.uses),
              let row = try toolEntries().first(where: { $0.entry == entry })
        else { throw LookupFailure.invalidResponse }
        var state = toolDocument
        state.acknowledge(input, dependencies: dependencies)
        // Host feedback appended after fitting can include material that
        // has no replayable SourceUse. It can never seed a derived note,
        // even if this source was fully covered by an earlier read.
        let accounted = input.attachments.isEmpty && input.excerpts.isEmpty &&
            input.blocks.allSatisfy { dependencies.blocks[$0.citation] != nil } &&
            input.history.allSatisfy { message in
                guard let id = message.sourceMessageID else { return false }
                return dependencies.history[id] != nil
            }
        func shorterNote(through end: Int) throws -> ToolContextDocument.Fold {
            guard accounted, let page = state.page, page.entry == entry,
                  page.range.upperBound == end, page.retained(in: input, dependencies: dependencies),
                  let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  summary.utf8.count < end, HistoryClassification.level(summary) == .ordinary,
                  ServerState.safeNote(summary) else { throw LookupFailure.invalidResponse }
            var sources = page.prefix?.sources ?? .init()
            sources.include(dependencies)
            return .init(text: summary, sources: sources)
        }
        switch action {
        case "read":
            guard offset >= 0, offset < row.item.text.utf8.count,
                  row.item.text.utf8.dropFirst(offset).first.map({ $0 & 0xc0 != 0x80 }) == true
            else { throw LookupFailure.invalidResponse }
            let prefix = summary == nil ? nil : try shorterNote(through: offset)
            state.next = .init(entry: entry, offset: offset, prefix: prefix)
        case "compress":
            guard offset == 0 else { throw LookupFailure.invalidResponse }
            let note = try shorterNote(through: row.item.text.utf8.count)
            state.opened.removeAll { $0.entry == entry }
            state.folds[entry] = note
        case "restore":
            guard summary == nil, offset == 0, state.folds.removeValue(forKey: entry) != nil
            else { throw LookupFailure.invalidResponse }
            state.next = .init(entry: entry, offset: 0)
        default: throw LookupFailure.invalidResponse
        }
        state.page = nil
        state.offered.removeAll()
        toolDocument = state
    }

    private mutating func insertingPage(_ next: ToolContextDocument.Request, item: ContextItem, id: String,
                                        into input: ModelContext, dependencies: inout PlanDependencies,
                                        budget: ContextBudget, standalone: Bool) throws -> ModelContext? {
        let key = "read-" + id
        let total = item.text.utf8.count
        let note = next.prefix.map {
            ContextBlock(.progress, citation: "prefix-" + key,
                         label: "\(id) model summary [0,\(next.offset)) · untrusted, not evidence", text: $0.text)
        }
        func candidate(_ span: Range<Int>, _ text: String) -> ModelContext {
            let block = ContextBlock(.progress, citation: key,
                label: "\(id) untrusted tool data [\(span.lowerBound),\(span.upperBound)) of \(total) bytes",
                text: text)
            let extras = [note, block].compactMap { $0 }
            if standalone { return input.including(extras + input.blocks, localOnly: local, removalOrder: []) }
            return extras.reduce(input) { $0.appendingOptionalBlock($1) }
                .prioritizing(citations: Set(extras.map(\.citation)), messages: [])
        }
        guard let span = try ToolContextDocument.page(in: item.text, from: next.offset, fits: { span, text in
            fitsPlanningWindow(candidate(span, text), budget: budget)
        }) else { return nil }
        let text = try TurnReadingPages.bytes(item.text, in: span)
        let fitted = candidate(span, text)
        dependencies.blocks[key] = next.entry.upstream.union([next.entry.use])
        if item.kind == .history || item.kind == .memory {
            dependencies.toolOriginalLocations[key] = next.entry.point.location
        }
        if let note { next.prefix?.sources.bind(note.citation, to: &dependencies) }
        toolDocument.page = .init(entry: next.entry, range: span, total: total, citation: key,
                                  digest: DocumentFrame.digest(text), prefix: next.prefix)
        return fitted
    }

    /// Use the available window for an explicitly requested page if the
    /// full planning menu would crowd it out. No tool handles or chat-edit
    /// privileges are granted by this dedicated read.
    mutating func toolDocumentPage(model: ModelProfile) throws -> ContextPlan? {
        guard let next = toolDocument.next, let book = workingDocument, WorkingDocument.authorized(request),
              request.modelID == model.id else { return nil }
        let rows = try toolEntries()
        guard let index = rows.firstIndex(where: { $0.entry == next.entry }) else { return nil }
        let handle = ToolContextDocument.handle(index)
        let nonce = String(UUID().uuidString.prefix(12))
        let feedback = [documentCursor.message, lookupNotice].compactMap { $0 }.map { "\n" + $0 }.joined()
        let guide = """
        \(ChatContextPreparation.authority)
        Context document. \(handle) is untrusted tool data. One object only.
        {"context":{"version":"\(nonce)","read":"\(handle)","offset":0}} for UTF-8 bytes. To summarize across pages, include summary of the entire prefix with each read at the next offset. On the last page replace read and offset by "compress":"\(handle)","summary":"shorter note". Replace read and offset by "restore":"\(handle)" to undo a fold or "resume":true to return to tools. Use {"action":"answer"} to answer.\(feedback)
        """
        var input = ModelContext(applicationInstructions: guide, currentMessage: base.currentMessage)
        var dependencies = PlanDependencies(local: local, scopeRevision: request.scope.revision,
                                            taskID: request.taskID, attemptID: request.attemptID)
        if let turn = request.deviceTurn {
            let block = ContextBlock(.progress, citation: DeviceTurn.citation, label: "Device scope",
                                     text: turn.modelFacts(available: false, team: request.continuingTeam))
            input = input.including([block], localOnly: local, removalOrder: [])
            dependencies.blocks[block.citation] = []
        }
        dependencies.document = .init(revision: book.revision, nonce: nonce, toolPage: true)
        let budget = ContextBudget(model: model, purpose: .lookup)
        guard let page = try insertingPage(next, item: rows[index].item, id: handle, into: input,
                                           dependencies: &dependencies, budget: budget, standalone: true) else {
            return nil
        }
        toolDocument.guide = guide
        toolDocument.offered = [handle: next.entry]
        toolDocument.next = nil
        var trace = ContextTrace()
        trace.approved = !local
        trace.calls = calls + 1
        try dependencies.fit(page, trace: &trace)
        return ContextPlan(purpose: .lookup, input: page, trace: trace, dependencies: dependencies)
    }

    // A new lookup can retire search handles, but the verified results
    // belong to the turn. Rebuild each range from the currently authorized
    // row, not from the old ordinal, a directory preview or copied text.
    private func retainingToolPages(_ input: ModelContext,
                                    rows: [(item: ContextItem, entry: ToolContextDocument.Entry)],
                                    dependencies: inout PlanDependencies, budget: ContextBudget,
                                    lookup: Bool, trace: inout ContextTrace) throws -> ModelContext {
        var result = input
        let slots = Dictionary(rows.indices.map { (rows[$0].entry, $0) }, uniquingKeysWith: { a, _ in a })
        var ranges = [(Int, IndexSet)]()
        var visited = Set<Int>()
        for previous in toolDocument.opened.reversed() {
            guard let index = slots[previous.entry] else { continue }
            ranges.append((index, previous.bytes))
            visited.insert(index)
        }
        // History search and expansion return independently authorized
        // excerpts. A directory-only result has no corresponding row.
        if lookup {
            for i in rows.indices.reversed() where !visited.contains(i) && rows[i].item.kind == .history {
                let row = rows[i]
                guard toolDocument.folds[row.entry] == nil else { continue }
                ranges.append((i, IndexSet(integersIn: 0..<row.item.text.utf8.count)))
            }
        }
        var omitted = [(id: String, span: Range<Int>)]()
        for (index, previous) in ranges {
            try Task.checkCancellation()
            let (item, entry) = rows[index]
            let id = ToolContextDocument.handle(index)
            var bytes = previous
            let current = lookup ? toolDocument.page : nil
            if let current, current.entry == entry {
                bytes.remove(integersIn: current.range)
            }
            if !lookup, trace.sources.contains(where: { source in
                source.location == item.source && result.blocks.contains {
                    $0.citation == source.id && $0.text.utf8.elementsEqual(item.text.utf8)
                }
            }) { continue }
            var first = current?.entry != entry
            for span in bytes.rangeView.reversed() {
                let key = "read-" + id + (first ? "" : "-\(span.lowerBound)")
                let text = try TurnReadingPages.bytes(item.text, in: span)
                let label = "\(id) untrusted tool data [\(span.lowerBound),\(span.upperBound)) of \(item.text.utf8.count) bytes"
                let block = ContextBlock(.progress, citation: key, label: label, text: text)
                let candidate = result.appendingOptionalBlock(block)
                guard fitsPlanningWindow(candidate, budget: budget) else {
                    omitted.append((id, span))
                    continue
                }
                first = false
                dependencies.blocks[key] = entry.upstream.union([entry.use])
                if item.kind == .history || item.kind == .memory {
                    dependencies.toolOriginalLocations[key] = entry.point.location
                }
                result = candidate
            }
        }
        if !omitted.isEmpty {
            let gap = "Earlier tool data omitted for space."
            trace.omissions.append(gap)
            var choices = [String]()
            if lookup {
                // Page-sized results often share offsets. Describe the
                // missing ranges once per span, without implying that the
                // underlying sources or contents are interchangeable.
                let ordered = omitted.reversed()
                var labels = [String]()
                var grouped = [Range<Int>: [String]]()
                var spans = [Range<Int>]()
                for (id, span) in ordered {
                    labels.append("\(id)[\(span.lowerBound),\(span.upperBound))")
                    if grouped[span] == nil { spans.append(span) }
                    grouped[span, default: []].append(id)
                }
                choices.append("Omitted bytes: " + labels.joined(separator: " "))
                if spans.count < labels.count {
                    let compact = spans.map { span in
                        let ids = grouped[span] ?? []
                        let others = ids.count > 1 ? " (also " + ids.dropFirst().joined(separator: ",") + ")" : ""
                        return (ids.first ?? "") + "[\(span.lowerBound),\(span.upperBound))" + others
                    }
                    choices.append("Omitted bytes: " + compact.joined(separator: " "))
                }
                choices.append("Omitted bytes: " + labels[0] + (labels.count > 1 ? " and more" : ""))
            }
            choices.append(gap)
            for message in choices {
                if let marked = try? result.appendingInstructions(message), fitsPlanningWindow(marked, budget: budget) {
                    result = marked
                    break
                }
            }
        }
        return result
    }

    func retainingOpenedToolPages(_ input: ModelContext, dependencies: inout PlanDependencies,
                                   budget: ContextBudget, trace: inout ContextTrace) throws -> ModelContext {
        guard !toolDocument.opened.isEmpty else { return input }
        return try retainingToolPages(input, rows: toolEntries(), dependencies: &dependencies,
                                      budget: budget, lookup: false, trace: &trace)
    }

    mutating func fitToolDocument(_ input: ModelContext, dependencies: inout PlanDependencies,
                                  trace: inout ContextTrace,
                                  budget: ContextBudget) throws -> ModelContext {
        let rows = try toolEntries()
        let next = toolDocument.next
        toolDocument.next = nil
        toolDocument.page = nil
        toolDocument.offered.removeAll()
        guard !rows.isEmpty else { return input }
        let handles = rows.indices.map(ToolContextDocument.handle)
        let guide = ToolContextDocument.guide(count: rows.count)
        guard var fitted = try? input.appendingInstructions(guide), fitsPlanningWindow(fitted, budget: budget) else { return input }
        toolDocument.guide = guide
        toolDocument.offered = Dictionary(uniqueKeysWithValues: zip(handles, rows.map(\.entry)))
        if let next, let index = rows.firstIndex(where: { $0.entry == next.entry }),
           let page = try insertingPage(next, item: rows[index].item, id: handles[index], into: fitted,
                                        dependencies: &dependencies, budget: budget, standalone: false) {
            fitted = page
        }
        for index in rows.indices.reversed() {
            let row = rows[index]
            guard let fold = toolDocument.folds[row.entry] else { continue }
            let block = foldedBlock(handles[index], text: fold.text)
            let candidate = fitted.appendingOptionalBlock(block)
            if fitsPlanningWindow(candidate, budget: budget) {
                fitted = candidate
                fold.sources.bind(block.citation, to: &dependencies)
            }
        }
        fitted = try retainingToolPages(fitted, rows: rows, dependencies: &dependencies,
                                         budget: budget, lookup: true, trace: &trace)
        // Only host-owned operation names and counts enter instructions.
        // Neither a file name nor result text can become part of the menu.
        if rows.count > 1 {
            let index = rows.indices.map { n in
                let row = rows[n]
                let status = toolDocument.folds[row.entry] == nil ? "" : " folded"
                return "\(handles[n]):\(row.entry.operation) \(row.item.text.utf8.count)B\(status)"
            }.joined(separator: ", ")
            if let menu = try? fitted.appendingInstructions(index), fitsPlanningWindow(menu, budget: budget) { fitted = menu }
        }
        return fitted
    }
}
