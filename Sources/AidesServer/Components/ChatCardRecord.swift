import AidesCore
import Foundation

/// Private host metadata. A row ID never arrives from the model or client.
/// Only summaries with no expiry are included in workspace rows.
struct ChatCardRecord: Codable, Sendable {
    struct Row: Codable, Sendable {
        let id: String
        let version: Int

        init?(_ value: CJ) {
            guard let id = value["id"]?.stringValue, (1...256).contains(id.utf8.count),
                  let version = value["version"]?.intValue, version >= 0 else { return nil }
            self.id = id
            self.version = version
        }
    }

    let card: ComponentChatCard
    let source: SourceLocation
    let stamp: String
    let attempt: UUID
    let revision: Int?
    let records: [Row?]
    let declaration: String
    let pageGrant: String?
    let targetGrant: String?
    let receipt: UUID?
    let authorizedBy: [UUID]
    let gitPin: GitChatPin?
    private let fileChecks: ChatCardFiles?
    let seal: String

    var expires: Date? { card.expires }
    var task: UUID { card.task }

    struct Authority {
        let binding: ComponentBinding
        let package: InstalledComponent
        let operation: ComponentContextRead
        let execution: CJ
        let settings: CJ
        let documents: ChatCardDocuments?
        let requiresListReview: Bool
        let stamp: String

        init(state: ServerState, request: ContextRequest, source: SourceLocation, operation name: String) throws {
            let denied = ComponentAdapterError.denied
            try state.requirePairedDevice(request.deviceID)
            try request.validateFormat()
            let binding = try state.activeBinding(source.id)
            guard request.scope.workspaceID == state.workspaceID,
                  let chat = state.app.chats.first(where: { $0.id == request.scope.chatID }),
                  request.accepts(try state.resolve(chat)), request.deviceTurn?.clarify != true,
                  let basis = request.basis, basis.agentVersion == 1,
                  basis.epoch(for: binding) == state.componentEpoch(binding),
                  binding.kind == .connector, binding.area == request.scope.areaID,
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == request.scope.projectID }),
                  binding.version == source.version, binding.generation != nil,
                  let package = state.installed?[binding.component], package.installation != nil,
                  package.generation != nil, basis.allows(binding, package: package),
                  let settings = state.components.settings[binding.id],
                  let item = try ComponentContextRead.available(binding, package: package, state: state,
                                                               basis: basis, offset: 0).first(where: { $0.id == name }),
                  let execution = item.descriptor["execution"], execution["proposes"] == nil,
                  item.descriptor["availability"]?.strings.contains("agent") == true,
                  source.position.hasPrefix("operation/" + name + "/" + String(item.revision ?? -1) + "/")
            else { throw denied }
            let target = request.deviceTurn?.target
            let cloud = !basis.target.provider.isLocal
            if let target { try state.requirePairedDevice(target) }
            if AppleHost.matches(execution) {
                // Recheck the execution target against the frozen source.
                // Temporary card pickup separately checks the original requester.
                _ = try AppleHost.selection(item.descriptor, caller: "agent", binding: binding,
                    settings: settings, state: state, cloud: cloud, target: target)
            } else if SystemSamplingHost.matches(execution) {
                _ = try SystemSamplingHost.selection(settings, state: state, cloud: cloud, target: target)
            } else if let target, target != request.deviceTurn?.host { throw denied }
            if execution["adapter"] == .string("cli") {
                guard let path = state.components.directories[binding.id],
                      settings["directoryID"]?.text == (try ComponentAdapterHost.directoryID(URL(fileURLWithPath: path)))
                else { throw denied }
            }
            self.binding = binding
            self.package = package
            self.operation = item
            self.execution = execution
            self.settings = settings
            let documents = try ChatCardDocuments(execution: execution, binding: binding, state: state)
            let action = try state.actionStamp(request)
            self.documents = documents
            let stamp = try documents?.stamp(action) ?? action
            // Older cloud list cards could contain rows outside the column
            // projection. They lack this attestation and cannot be promoted
            // after recovery or served by a previously issued locator.
            requiresListReview = cloud && ReadConditions.pagedList(item)
            self.stamp = requiresListReview ? try TaskBasis.fingerprint(["whole-list-card-v1", stamp]) : stamp
        }

        // Earlier installations may not have passed the current declaration
        // checks. Recheck on issuance and replay. Only the native map receipt
        // can present Apple Maps results, regardless of the declared layout.
        static func allowsGenericCard(execution: CJ, layout: String?) -> Bool {
            guard layout != "map", execution["profile"]?["id"] != .string(MapControl.profile) else { return false }
            if let profile = execution["profile"]?["id"]?.stringValue,
               let uses = ServiceGroupPurpose.ceiling(for: profile) {
                // A native-only View must not become an Agent or history
                // projection through a generic or legacy card declaration.
                return uses.contains(.display) && !uses.isDisjoint(with: [.localModel, .cloudModel])
            }
            return true
        }

        /// The same connector can have several read operations. An active
        /// private turn for one of them cannot authorize another one's card.
        func permitsReceipt(_ receipt: UUID?, lease: MailTurn?) -> Bool {
            guard operation.managedUse else { return true }
            guard let use = lease?.serviceUse, use.receipt == receipt,
                  use.operation == operation.descriptor else { return false }
            return use.grant.permits(.display, current: use.grant.sources)
        }

        /// A temporary Agent-only declaration may live on an unrelated human
        /// View. It never borrows that View's identity, grant or navigation.
        func match(in state: ServerState, request: ContextRequest, entryPath: String? = nil)
            throws -> (path: String, summary: ChatSummaryDeclaration, page: ComponentBinding?) {
            let denied = ComponentAdapterError.denied
            var readOnly: (String, ChatSummaryDeclaration, ComponentBinding?)?
            for (kind, entry) in package.manifest.entries where kind == .view || kind == .widget {
                guard entryPath == nil || entryPath == entry.entry,
                      let page = package.definitions?[entry.entry],
                      let summary = try ChatSummaryDeclaration.parse(page).first(where: {
                          $0.connector == binding.entry && $0.operation == operation.id
                      }), Self.allowsGenericCard(execution: execution, layout: summary.layout) else { continue }
                if DictionaryChat.matches(execution) {
                    guard DictionaryChat.permits(summary) else { throw denied }
                }
                let required = (entry.requires ?? []).filter { $0.hasPrefix("connector:") }
                if summary.mode == "temporary", required != ["connector:" + binding.entry] {
                    return (entry.entry, summary, nil)
                }
                guard required == ["connector:" + binding.entry] else { throw denied }
                let candidates = pages(in: state, request: request, kind: kind, entry: entry.id)
                if candidates.count == 1 { return (entry.entry, summary, candidates.first) }
                // A declaration may describe an already approved Agent read
                // without granting a View. A previously bound View cannot
                // downgrade on replay: its original pageGrant must match.
                if readOnly == nil { readOnly = (entry.entry, summary, nil) }
            }
            if let readOnly { return readOnly }
            throw denied
        }

        private func pages(in state: ServerState, request: ContextRequest, kind: EntryKind,
                           entry: String) -> [ComponentBinding] {
            guard let basis = request.basis else { return [] }
            return (state.bindings ?? []).filter { candidate in
                candidate.kind == kind && candidate.component == binding.component &&
                candidate.area == binding.area && candidate.entry == entry &&
                (candidate.projects.isEmpty || candidate.projects.contains(where: { $0 == request.scope.projectID })) &&
                candidate.generation != nil && basis.allows(candidate, package: package) &&
                (try? state.activeBinding(candidate.id)) != nil &&
                (try? state.pageConnector(candidate).id) == binding.id
            }
        }

        func target(of page: ComponentBinding?, in state: ServerState, request: ContextRequest) -> ComponentBinding? {
            guard let page else { return nil }
            if page.kind == .view { return page }
            guard page.kind == .widget, let target = package.definition(page)?["target"]?.stringValue else { return nil }
            let matches = pages(in: state, request: request, kind: .view, entry: target)
            return matches.count == 1 ? matches.first : nil
        }

        var collection: CJ? {
            guard execution["adapter"] == .string("storage"), execution["action"] == .string("list"),
                  let sets = package.definition(binding)?["datasets"]?.arrayValue else { return nil }
            let set = execution["slot"].map { slot in sets.first { $0["id"] == slot } }
                ?? (sets.count == 1 ? sets.first : nil)
            return set?["collections"]?.list.first { $0["id"] == execution["collection"] }?["schema"]
        }
    }

    init(state: ServerState, request: ContextRequest, source: SourceLocation, operation: String,
         result: CJ, partial: Bool, reviewedFullList: Bool = false, receipt: UUID? = nil, reviewers: [UUID] = [], now: Date = .now,
         dictionaryActionKey: String? = nil, gitPin: GitChatPin? = nil, fileChecks: ChatCardFiles? = nil) throws {
        let denied = ComponentAdapterError.denied
        let grant = try Authority(state: state, request: request, source: source, operation: operation)
        guard !grant.requiresListReview || (reviewedFullList && request.steering.sequence == 0) else { throw denied }
        let match = try grant.match(in: state, request: request)
        guard let attempt = request.attemptID, let installation = grant.package.installation,
              let output = grant.operation.descriptor["output"], let layout = match.summary.layout else { throw denied }
        let dictionary = DictionaryChat.matches(grant.execution)
        if dictionary {
            guard receipt == nil, let dictionaryActionKey,
                  source == (try DictionaryChat.location(binding: grant.binding, key: dictionaryActionKey))
            else { throw denied }
            try DictionaryChat.validate(result)
        } else if receipt == nil {
            let digest = LocalImport.digest(try JSONEncoder.sortedComponent(result))
            let position = "operation/" + operation + "/" + String(grant.operation.revision ?? -1) + "/" + digest
            guard source.position == position else { throw denied }
        }
        if GitChatPin.matches(grant.execution) {
            guard let gitPin, receipt == nil else { throw denied }
            try gitPin.validate(request: request, operation: grant.operation, state: state)
            try gitPin.check(result, declaration: match.summary)
        } else if gitPin != nil { throw denied }
        self.gitPin = gitPin
        if ChatCardFiles.matches(grant.execution) {
            guard let fileChecks, receipt == nil else { throw denied }
            try fileChecks.verify(in: state, request: request, binding: grant.binding)
        } else if fileChecks != nil { throw denied }
        self.fileChecks = fileChecks
        try grant.documents?.validate(result)
        let projection = try ChatCardProjection(result, fields: match.summary.fields, schema: output,
                                                collection: grant.collection, dictionary: dictionary, gitPin: gitPin,
                                                documentSearch: grant.documents != nil, execution: grant.execution)
        let execution = grant.execution
        let lease = state.context.mail[request.taskID]
        if grant.operation.privateTurn {
            guard receipt != nil, lease?.binding == source.id,
                  grant.permitsReceipt(receipt, lease: lease),
                  lease?.active(request.taskID, in: state) == true else { throw denied }
        } else if lease != nil { throw denied }
        // Native, local-file, service and private results cannot outlive their
        // current device lease. Only repeatable workspace data can be durable.
        let adapter = execution["adapter"]?.text
        let temporary = match.summary.mode == "temporary" || lease != nil
            || (adapter != "storage" && adapter != "javascript")
            || grant.settings["connection"] != nil || grant.operation.effects.contains("outbound")
        var expiry: Date?
        if temporary {
            var end = now.addingTimeInterval(300)
            if let lease { end = min(lease.expires, end) }
            if let receipt, let review = state.context.appleReviews[receipt] { end = min(end, review.expires) }
            if let seconds = grant.settings["expires"]?.intValue { end = min(end, Date(timeIntervalSince1970: Double(seconds))) }
            guard end > .now else { throw denied }
            expiry = end
        }
        let target = match.summary.mode == "summary" ? grant.target(of: match.page, in: state, request: request) : nil
        let page = target?.id
        var action: String?
        if let ref = match.summary.action, page != nil, grant.collection != nil, !temporary,
           let name = grant.package.definitions?[match.path]?["actions"]?.list.first(where: {
               $0["id"] == .string(ref)
           })?["operation"]?.stringValue, grant.settings["operations"]?.strings.contains(name) == true,
           let op = grant.package.definition(grant.binding)?["operations"]?.list.first(where: { $0["id"] == .string(name) }),
           OperationEligibility.permits(op, "view"), !projection.partial, !partial,
           projection.records.allSatisfy({ $0 != nil }), !projection.records.isEmpty {
            action = ref
        }
        if adapter == "storage" {
            guard result["revision"]?.intValue == grant.operation.revision, grant.operation.revision != nil else { throw denied }
        }
        let rows = grant.collection != nil ? projection.records : Array(repeating: nil, count: projection.rows.count)
        let card = ComponentChatCard(id: UUID(), task: request.taskID, installation: installation,
            binding: source.id, page: page, component: grant.package.manifest.name, operation: operation,
            source: String(grant.operation.choiceTitle.prefix(160)), layout: layout, fields: match.summary.fields,
            rows: projection.rows, partial: partial || projection.partial, createdAt: now, expires: expiry, action: action,
            serviceStatus: projection.serviceStatus)
        self.card = card
        self.attempt = attempt
        self.source = source
        self.revision = grant.operation.revision
        self.records = rows
        self.declaration = match.path
        self.pageGrant = try match.page.map { try state.pageGrant($0, grant.binding) }
        self.targetGrant = try target.map { try state.pageGrant($0, grant.binding) }
        self.stamp = grant.stamp
        self.receipt = receipt
        self.authorizedBy = reviewers
        self.seal = try Self.seal(card, rows: rows, stamp: grant.stamp, source: source, gitPin: gitPin)
    }

    private static func seal(_ card: ComponentChatCard, rows: [Row?], stamp: String, source: SourceLocation,
                             gitPin: GitChatPin?) throws -> String {
        var parts = try [TaskBasis.fingerprint(card), TaskBasis.fingerprint(rows), stamp, TaskBasis.fingerprint(source)]
        if let gitPin { parts.append(try TaskBasis.fingerprint(gitPin)) }
        return try TaskBasis.fingerprint(parts)
    }

    /// An immutable collection revision is necessary but never substitutes
    /// for the identity and version of an individually selectable record.
    private func checkRecords(in state: ServerState, grant: Authority) throws {
        let conflict = ComponentAdapterError.conflict
        var expected = [String:Int]()
        for (index, identity) in records.enumerated() {
            guard let identity else { continue }
            guard expected.updateValue(index, forKey: identity.id) == nil else { throw conflict }
        }
        guard !expected.isEmpty else { return }
        let access = try state.storageAccess(grant.binding, execution: grant.execution)
        guard access.dataset.revision == revision, let name = grant.execution["collection"]?.stringValue,
              let collection = access.dataset.records[name] else { throw conflict }
        for row in collection {
            guard let id = row["id"]?.stringValue, let index = expected.removeValue(forKey: id) else { continue }
            guard row["version"]?.intValue == records[index]?.version else { throw conflict }
            for (path,value) in card.rows[index] {
                let fields = path.split(separator: ".")
                guard fields.first == "items", fields.count >= 2,
                      access.projection?.contains(String(fields[1])) != false else { throw conflict }
                let saved = fields.dropFirst().reduce(Optional(row)) { $0?[String($1)] }
                guard saved == value else { throw conflict }
            }
            if expected.isEmpty { return }
        }
        throw conflict
    }

    func verify(in state: ServerState, request: ContextRequest, device: UUID, now: Date = .now) throws {
        let denied = ComponentAdapterError.denied
        // Display-only widget rows cannot be replayed through the durable
        // Agent summary store, even if an imported row carries a valid shape.
        guard card.reading == nil, task == request.taskID, card.binding == source.id, records.count == card.rows.count,
              expires == nil || (device == request.deviceID && (expires ?? .distantPast) > now),
              seal == (try Self.seal(card, rows: records, stamp: stamp, source: source, gitPin: gitPin)) else { throw denied }
        let grant = try Authority(state: state, request: request, source: source, operation: card.operation)
        if DictionaryChat.matches(grant.execution) {
            guard device == request.deviceID, expires != nil, receipt == nil,
                  card.action == nil, card.page == nil else { throw denied }
        }
        guard !grant.requiresListReview || request.steering.sequence == 0,
              grant.package.installation == card.installation, stamp == grant.stamp,
              revision == grant.operation.revision else { throw denied }
        let match = try grant.match(in: state, request: request, entryPath: declaration)
        let target = match.summary.mode == "summary" ? grant.target(of: match.page, in: state, request: request) : nil
        guard card.fields == match.summary.fields, card.layout == match.summary.layout,
              pageGrant == (try match.page.map { try state.pageGrant($0, grant.binding) }),
              targetGrant == (try target.map { try state.pageGrant($0, grant.binding) }),
              card.page == target?.id,
              card.action == nil || card.action == match.summary.action else { throw denied }
        if GitChatPin.matches(grant.execution) {
            guard let gitPin, expires != nil, device == request.deviceID, receipt == nil,
                  card.action == nil else { throw denied }
            try gitPin.validate(request: request, operation: grant.operation, state: state)
        } else if gitPin != nil { throw denied }
        if ChatCardFiles.matches(grant.execution) {
            guard let fileChecks, expires != nil, device == request.deviceID,
                  receipt == nil, card.action == nil else { throw denied }
            try fileChecks.verify(in: state, request: request, binding: grant.binding)
        } else if fileChecks != nil { throw denied }
        try checkRecords(in: state, grant: grant)
        for reviewer in authorizedBy { try state.requirePairedDevice(reviewer) }
        if grant.operation.privateTurn {
            guard expires != nil, let lease = state.context.mail[task], lease.binding == source.id,
                  grant.permitsReceipt(receipt, lease: lease), lease.active(task, in: state) else { throw denied }
        }
        if let receipt {
            guard let row = state.components.receipts[receipt], row["status"] == .string("ok"),
                  row["source"] == .string("agent"), row["task"]?.uuid == task,
                  row["binding"]?.uuid == source.id, row["device"]?.uuid == request.deviceID else { throw denied }
        }
    }
}
