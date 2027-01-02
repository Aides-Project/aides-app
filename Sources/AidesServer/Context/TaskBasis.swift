import AidesCore
import Foundation
import Vapor

/// Private, immutable upper bound. Fingerprints contain no document bytes,
/// preview text or credentials. Only a later plan can make an item necessary.
struct TaskBasis: Codable, Sendable {
    // Absent when an older host derived the scope from a conversation.
    var selectionPolicy: Int? = AppState.currentInputPolicy
    struct Model: Codable, Equatable, Sendable {
        let id: UUID
        let provider: ProviderKind
        let identifier: String
        let endpoint: String
        let connection: UUID?
        private(set) var window: Int?

        init(_ profile: ModelProfile) {
            id = profile.id
            provider = profile.kind
            identifier = profile.model
            endpoint = profile.endpoint
            connection = profile.connectionID
            window = profile.contextLength
        }

        /// Only for already completed same-chat history. A capacity change
        /// is not a new recipient. Dispatch still compares the whole target.
        func sameHistoryRecipient(as other: Self?) -> Bool {
            guard var other else { return false }
            if provider == .chatGPT, connection != nil { other.window = window }
            return self == other
        }
    }

    struct Reference: Codable, Sendable {
        let scope: ResolvedScope
        let digest: String
    }

    // Decode old file grants and verify existing receipts. No new file
    // grant is derived from the spelling of an ordinary chat message.
    struct NamedFile: Codable, Sendable {
        private let digest: String
        private let gitPathDigest: String?
        let repositoryStatus: Bool
        var repositoryPages: [String: String]? = [:]

        private static func stamp(_ name: String) -> String {
            LocalImport.digest(Data(name.precomposedStringWithCanonicalMapping.utf8))
        }

        func matches(_ name: String) -> Bool { digest == Self.stamp(name) }

        // Git can track canonically equivalent names as two byte-distinct
        // paths. Older, normalized folder stamps cannot prove a Git target.
        func matchesGitPath(_ path: String) -> Bool {
            gitPathDigest == LocalImport.digest(Data(path.utf8))
        }
    }

    let target: Model
    let method: CloudConnectionMethod?
    let reviewer: Model?
    let refiner: Model?
    let refinementEpoch: UUID?
    let automaticEpochs: [UUID?]
    let approvedCloud: Bool
    let cloudPreferenceRevision: Int?
    let selectionDigest: String
    let originDigest: String
    let attachmentDigest: String?
    let reference: Reference?
    let notes: [String: String]
    let bindings: [String: String]
    let packages: [String: String]
    let documents: [String: String]
    // Absent on older runs. Never grant operations from current settings on resume.
    let operationGrants: [String: String]?
    // Legacy settings-only grants never acquire a network or mutation capability on retry.
    var agentVersion: Int?
    // Only new, interactive, ordinary admissions create these pins. Neither
    // an older selection nor the mere presence of a connector is a grant.
    static let continuousTools = 2
    var ordinaryToolsVersion: Int?
    var hostToolOffer: AgentToolOffer?
    var defaultTools: Bool {
        selectionPolicy == AppState.currentInputPolicy && ordinaryToolsVersion == Self.continuousTools && agentVersion == 1
    }
    // Absent on previously admitted tasks, even if their lookup flag was on.
    var subagentVersion: Int?
    // Only new admissions can enable the API's set-wide document action.
    var apiDocumentChecksVersion: Int?
    // Only a newly admitted continuing team can use the remaining model
    // window for generation. A restored legacy pin never gains that option.
    var continuingWindow: Bool?
    // Home comparison permission is independent of ordinary discovery.
    var researchSubagentDigest: String?
    var selectedConnectors: [UUID]?
    var deviceDigest: String?
    var componentEpoch: UUID?
    // Sparse overrides for independently revoked memberships. A legacy
    // request is still bound to its original Area epoch, never today's.
    var memberEpochs: [String:UUID]?

    func epoch(for binding: ComponentBinding) -> UUID? {
        memberEpochs?[binding.component] ?? componentEpoch
    }
    // Absent on pre-upgrade turns. Resume must never infer a new ceiling.
    var workspaceRead: WorkspaceReadBasis?
    var recall: RecallPolicy?
    var scopedRecall: Bool?
    var sourceLimits: RecallSources?
    // A separate, non-discoverable local projection. Absence on older pins
    // never confers access, even if the wording would qualify today.
    var adjacentReplyDigest: String?
    var lookupScope: LookupScope?
    var suppressAutomaticDocuments: Bool?
    var namedFile: NamedFile?

    var blocksDiscovery: Bool { recall == .selectedOnly || lookupScope?.canDiscover == false }
    var isolated: Bool {
        if sourceLimits?.chat == false || recall == .selectedOnly || lookupScope == .messageOnly || lookupScope?.named == true { return true }
        // A single local grant can be the whole source boundary. Use the
        // frozen limits on replay, never the current text or catalog. An
        // ordinary local lookup also has a workspace basis, even if empty.
        return target.provider.isLocal && recall == .excluded && lookupScope == .noMethods &&
            suppressAutomaticDocuments == true && workspaceRead == nil && notes.isEmpty && documents.isEmpty &&
            bindings.count == 1 && selectedConnectors?.count == 1 && operationGrants?.count == 1
    }
    var displayWidgetStamp: String?

    static func fingerprint(_ value: some Encodable) throws -> String {
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        return LocalImport.digest(try encoder.encode(value))
    }

    func allows(_ note: ContextNote) -> Bool {
        guard sourceLimits?.permits(note) != false, let stamp = notes[note.id.uuidString], note.availableForRead(through: .max) else { return false }
        return stamp == (try? Self.fingerprint(note))
    }

    func allows(_ binding: ComponentBinding, package: InstalledComponent) -> Bool {
        let id = binding.id.uuidString
        let page = binding.kind == .view ? namedFile?.repositoryPages?[id] : nil
        guard binding.enabled, binding.component == package.storageKey,
              let stamp = bindings[id] ?? page else { return false }
        if let entry = packages[binding.component] {
            return stamp == (try? Self.fingerprint(binding)) && entry == (try? Self.fingerprint(package))
        }
        // In v2 only the package key differed. Compare the original bytes
        // against BOTH frozen commitments. Never recalculate the authority.
        guard operationGrants == nil, binding.kind == .connector, package.definitions == nil,
              let entry = packages[package.manifest.id] else { return false }
        var prior = binding
        prior.component = package.manifest.id
        var archived = package
        archived.installation = nil
        return stamp == (try? Self.fingerprint(prior)) && entry == (try? Self.fingerprint(archived))
    }

    func allows(_ doc: LibraryDocument) -> Bool {
        guard let stamp = documents[doc.id.uuidString] else { return false }
        return stamp == (try? Self.fingerprint(doc))
    }

    func allows(reference message: Message, in scope: ResolvedScope) -> Bool {
        guard let reference, reference.scope.workspaceID == scope.workspaceID,
              reference.scope.path == scope.path else { return false }
        return reference.digest == (try? Self.fingerprint(message))
    }
}


extension ContextRequest {
    /// Called only inside message submission, after the server has resolved the
    /// chat, device and model. No read of component or document files occurs.
    mutating func freeze(work: Run, model: ModelProfile, in state: ServerState) throws {
        guard basis == nil, basisVersion == nil, work.id == taskID, work.modelID == model.id,
              let chat = state.app.chats.first(where: { $0.id == scope.chatID }),
              try state.resolve(chat) == scope, let message = chat.messages.first(where: { $0.id == origin }),
              work.chatID == chat.id, work.matches(message) else {
            throw StorageError("The original request could not be verified.")
        }
        let local = model.kind.isLocal
        let attached = state.pendingChatAttachments?[taskID]?.files.isEmpty == false
        let supplied = selection?.hasSelectedMaterial(attachments:attached) ?? attached
        let approved = Set(selection?.approved ?? [])
        let copies = Set(selection?.documents ?? [])
        let standalone = projectWork == nil && editIntent == nil && work.handoffID == nil && sensitiveReply == nil &&
            state.pendingChatAttachments?[taskID] == nil
        if let interval = selection?.reviewedInterval {
            guard standalone, work.approvedCloud, interval.chat == work.chatID,
                  selection?.validIntervalPicks == true, interval.route == ChatModelRoute(model, in: state.app),
                  try MemoryWorkspaceAdapter().reviewedSources(interval, device: deviceID, state: state) == selection?.workspaceSources
            else { throw Abort(.conflict, reason: "Review this conversation range again.") }
        }

        let sources = selection?.workspaceSources ?? []
        let interval = selection?.reviewedInterval != nil
        let comparison = homeResearch?.sourceEpoch != nil
        let report = selection?.analysisConnector != nil || selection?.reportCanvas != nil
        let exclusive = selection?.selectedOnly == true
        let messageOnly = selection?.limitedToMessage == true || selection?.delivery != nil
        if let delivery = selection?.delivery {
            guard selection?.scopedComparisonOnly == true, homeResearch == nil, standalone,
                  delivery.permitsInline(message.text, local: local)
            else { throw Abort(.badRequest, reason: SharedSubagentGrant.pairNotice) }
        }
        // Freeze Area capabilities independently from the broader workspace
        // source search. A document/reference remains a concrete selection.
        let legacySearch = selection?.lookup == true && !messageOnly && !exclusive && !interval && !comparison && !report
        let ordinary = chat.role == .task && permitsDefaultTools && work.handoffID == nil &&
            work.operationSeal == nil && work.editSeal == nil &&
            ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1"
        let discover = ordinary || legacySearch
        let direct = local && !exclusive && !messageOnly && !interval && !comparison && !report
        let connectorIDs = direct ? Set((state.bindings ?? []).filter {
            $0.kind == .connector && approved.contains($0.id)
        }.map(\.id)) : []
        let lookup: LookupScope = messageOnly ? .messageOnly :
            discover || !connectorIDs.isEmpty || (direct && selection?.skill != nil) ? .standard : .noDiscovery
        let recall: RecallPolicy = exclusive ? .selectedOnly :
            (messageOnly || interval || comparison ? .excluded : .standard)
        if messageOnly {
            guard standalone, !supplied, selection?.skill == nil, selection?.reference == nil,
                  sources.isEmpty, !report, !exclusive else { throw Abort(.badRequest) }
        }
        if exclusive {
            guard supplied else {
                throw Abort(.badRequest, reason:"Select a document or attach the material to use for this message.")
            }
            guard selection?.compatibleWithSelectedOnly != false,
                  sensitiveReply == nil, work.handoffID == nil, projectWork == nil, editIntent == nil,
                  deviceTurn?.action == nil else {
                throw Abort(.badRequest, reason:"Review the selected material separately from other sources and actions.")
            }
        }
        if report {
            guard selection?.acceptsReport(local: local) == true, sensitiveReply == nil,
                  handoffDigest == nil, !work.approvedCloud else {
                throw StorageError("Review this report and its local sources.")
            }
        }
        var notes = [String: String]()
        var bindings = [String: String]()
        var packages = [String: String]()
        var documents = [String: String]()
        var grants = [String: String]()
        var selected = [UUID]()

        let isolated = messageOnly || interval || exclusive || comparison
        if local {
            for note in state.context.notes.values where !isolated && scope.path.contains(note.scope) &&
                note.availableForRead(through: cutoff) {
                notes[note.id.uuidString] = try TaskBasis.fingerprint(note)
            }
        } else {
            // Expiry can advance between admission and freeze. Pin every
            // selected note or refuse the entire request before scheduling.
            let picked = try state.selectedCloudNotes(approved, in: scope, through: cutoff)
            guard !isolated || picked.isEmpty else {
                throw Abort(.conflict, reason: "Context changed. Review this selection again.")
            }
            for note in picked { notes[note.id.uuidString] = try TaskBasis.fingerprint(note) }
        }
        let skipCatalog = messageOnly || interval || comparison
        for binding in skipCatalog ? [] : state.bindings ?? [] where binding.enabled && state.componentsAllowed(binding) && state.bindingInTime(binding.id) && binding.area == scope.areaID &&
            (binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID })) {
            // A manual binding can be requested by the agent. It is never
            // loaded merely because it is present in this frozen catalog.
            if binding.kind == .skill && selection?.skill != binding.id &&
               (!discover || (!ordinary && binding.manual) || (!local && !(binding.eligible && (ordinary || approved.contains(binding.id))))) {
                continue
            }
            if !discover && !report && !connectorIDs.contains(binding.id) {
                if binding.kind == .view {
                    // Pin only navigation for the selected repository's own result card.
                    guard let id = state.components.settings[binding.id]?["connector"]?.uuid, connectorIDs.contains(id),
                          let source = try? state.pageConnector(binding), source.id == id,
                          let settings = state.components.settings[id], settings["directoryID"] != nil,
                          let package = state.installed?[binding.component], let page = package.definition(binding),
                          let summaries = try? ChatSummaryDeclaration.parse(page),
                          package.definition(source)?["operations"]?.list.contains(where: { op in
                              guard let name = op["id"]?.stringValue, settings["operations"]?.strings.contains(name) == true,
                                    GitChatPin.covers(op["execution"]) else { return false }
                              return summaries.contains { $0.mode == "summary" && $0.connector == source.entry && $0.operation == name }
                          }) == true else { continue }
                } else {
                    guard binding.kind == .skill || (binding.kind == .connector &&
                        state.documents?.contains(where: { $0.binding == binding.id && copies.contains($0.id) }) == true)
                    else { continue }
                }
            }
            guard let package = state.installed?[binding.component] else { continue }
            if packages[binding.component] == nil {
                packages[binding.component] = try TaskBasis.fingerprint(package)
            }
            bindings[binding.id.uuidString] = try TaskBasis.fingerprint(binding)
            if discover || connectorIDs.contains(binding.id), binding.kind == .connector, let settings = state.components.settings[binding.id],
               local || (binding.eligible && (ordinary || approved.contains(binding.id))) {
                if approved.contains(binding.id) { selected.append(binding.id) }
                grants[binding.id.uuidString] = try state.agentGrant(binding, settings)
            }
        }
        let connectors = Set((state.bindings ?? []).filter {
            $0.kind == .connector && bindings[$0.id.uuidString] != nil && (local || $0.eligible)
        }.map(\.id))
        for binding in state.bindings ?? [] where connectors.contains(binding.id) {
            for doc in state.contextDocuments(binding,local:local) where (!report && local) || approved.contains(doc.id) {
                if !discover && !report && !copies.contains(doc.id) { continue }
                documents[doc.id.uuidString] = try TaskBasis.fingerprint(doc)
            }
        }
        var reference: TaskBasis.Reference?
        if let id = selection?.reference {
            guard local, MemoryWorkspaceAdapter.canReference(id, in: state),
                  let source = state.app.chats.first(where: { $0.messages.contains { $0.id == id } }),
                  let text = source.messages.first(where: { $0.id == id && $0.role != .system }),
                  state.context.traces[id]?.restricted != true else { throw StorageError("Reference unavailable.") }
            reference = .init(scope: try state.resolve(source), digest: try TaskBasis.fingerprint(text))
        }
        let reviewer = state.app.models.first { $0.id == reviewModelID }.map(TaskBasis.Model.init)
        guard reviewer?.id == reviewModelID else { throw StorageError("The review model is unavailable.") }
        basisVersion = authorizationVersion
        basis = TaskBasis(target: .init(model), method: state.app.cloudConnection(for: model)?.method,
            reviewer: reviewer, refiner: nil, refinementEpoch: nil,
            automaticEpochs: scope.path.map { state.automaticEpochs?[$0] },
            approvedCloud: work.approvedCloud, cloudPreferenceRevision: work.cloudPreferenceRevision,
            selectionDigest: try TaskBasis.fingerprint(selection), originDigest: try TaskBasis.fingerprint(message),
            attachmentDigest: try state.pendingChatAttachments?[taskID].map { try TaskBasis.fingerprint($0) },
            reference: reference, notes: notes, bindings: bindings, packages: packages, documents: documents,
            operationGrants: grants.isEmpty ? nil : grants, agentVersion: 1,
            selectedConnectors: selected.isEmpty ? nil : selected, deviceDigest: try deviceTurn.map(TaskBasis.fingerprint),
            componentEpoch: scope.areaID.flatMap { state.components.areaEpochs?[$0] })
        if let area = scope.areaID, let members = state.componentMemberEpochs(in: area) {
            let epochs = members.filter { packages[$0.key] != nil }
            if !epochs.isEmpty { basis?.memberEpochs = epochs }
        }
        if let id = selection?.analysisConnector {
            let stamp = try state.analysisWidgetGrant(id, scope: scope).stamp
            basis?.displayWidgetStamp = stamp
        }
        if ordinary {
            documentSequence = 0
            basis?.ordinaryToolsVersion = TaskBasis.continuousTools
            let offer = state.agentToolOffer(for: deviceID)
            basis?.hostToolOffer = offer
        }
        basis?.lookupScope = lookup
        if !discover { basis?.suppressAutomaticDocuments = true }
        basis?.recall = recall
        basis?.scopedRecall = true
        if isolated { basis?.sourceLimits = RecallSources.none }
        if interval {
            let reviewed = try WorkspaceReadBasis(reviewedMessages: sources, revision: cutoff)
            basis?.workspaceRead = reviewed
        } else if comparison {
            let reviewed = try WorkspaceReadBasis(research: sources, revision: cutoff)
            basis?.workspaceRead = reviewed
            let digest = try homeResearch?.subagentDigest(self)
            basis?.researchSubagentDigest = digest
        } else if !skipCatalog, !report, sensitiveReply == nil, work.handoffID == nil,
                  projectWork == nil, editIntent == nil, selection?.analysisDocuments == nil,
                  selection?.canvasSummary == nil, selection?.canvasRevision == nil,
                  discover || !sources.isEmpty {
            let read = try WorkspaceReadBasis(in: state, scope: scope, local: local,
                cloudLookup: work.approvedCloud && discover, recall: !recall.excludesHistory,
                selectedKinds: discover ? nil : Set(sources.map(\.kind)),
                selectedSources: sources, automaticDocuments: discover || sources.contains(where: { $0.kind == .document }),
                activeRequest: self)
            basis?.workspaceRead = read
        }
        for source in selection?.workspaceSources ?? [] {
            try state.validateWorkspaceSource(source, for: self)
        }
        try freezeSubagents(message: message)
        if continuingTeam { basis?.continuingWindow = true }
    }

    var permitsWorkspaceDiscovery: Bool { basis?.defaultTools == true || selection?.lookup == true }

    var permitsDefaultTools: Bool {
        homeResearch == nil && handoffDigest == nil && sensitiveReply == nil && projectWork == nil &&
        editIntent == nil && editBlock == nil && selection?.limitedToMessage != true &&
        selection?.selectedOnly != true && selection?.reviewedInterval == nil &&
        selection?.chatBrowse == nil && selection?.agentTools == nil && selection?.subagents != true &&
        selection?.delivery == nil && selection?.sharedSubagentInput == nil &&
        selection?.canvasRevision == nil && selection?.canvasSummary == nil && selection?.reportCanvas == nil &&
        selection?.analysisConnector == nil && selection?.analysisDocuments == nil &&
        selection?.areaChange == nil && selection?.handoffChatID == nil
    }

    func validateFormat() throws {
        try validateExecutionTokenLimit()
        try checkChatBrowseFormat()
        try checkAgentToolFormat()
        try validateSubagentGrant()
        let reviewedChecks = basisVersion == 6 || basisVersion == 7 || basisVersion == 10
        guard reviewedChecks == (basis?.researchSubagentDigest != nil),
              (basisVersion == 3 || basisVersion == 4 || reviewedChecks) == (homeResearch != nil),
              homeResearch == nil || basisVersion == authorizationVersion else {
            throw StorageError("The research authorization is missing or changed.")
        }
        if let homeResearch { try homeResearch.check(self) }
        if let selection, selection.limitedToMessage {
            guard let basis, selection.compatibleWithMessageOnly || selection.compatibleWithPreferredName, selection.revision == scope.revision,
                  selection.preferenceRevision == preferenceRevision, basis.lookupScope == .messageOnly,
                  basis.recall == .excluded, basis.notes.isEmpty, basis.bindings.isEmpty, basis.documents.isEmpty,
                  basis.workspaceRead == nil, basis.cloudPreferenceRevision == nil, basis.attachmentDigest == nil,
                  deviceTurn == nil, projectWork == nil, editIntent == nil, sensitiveReply == nil, handoffDigest == nil,
                  (lookupCount ?? 0) == 0, followUps?.contains(where: { $0.display.mode == .steer }) != true
            else { throw StorageError("Invalid single-message authorization.") }
        }
        if let basis, basis.namedFile != nil, basis.lookupScope != .namedDocument || basis.operationGrants == nil {
            throw StorageError("Invalid file selection.")
        }
        if let basis, basis.lookupScope?.named == true {
            if let grants = basis.operationGrants {
                let ids = Set(selection?.approved ?? [])
                guard basis.target.provider.isLocal, !basis.approvedCloud, !ids.isEmpty, basis.documents.isEmpty,
                      basis.namedFile != nil, basis.lookupScope == .namedDocument, Set(basis.selectedConnectors ?? []) == ids,
                      Set(grants.keys) == Set(ids.map(\.uuidString)), Set(basis.bindings.keys) == Set(grants.keys)
                else { throw StorageError("Invalid selected folder authorization.") }
            } else if basis.selectedConnectors != nil { throw StorageError("Missing folder authorization.") }
            if let location = basis.workspaceRead {
                guard basis.target.provider.isLocal, !basis.approvedCloud, selection == nil,
                      basis.lookupScope == .namedDocument, basis.operationGrants == nil, basis.bindings.isEmpty,
                      basis.documents.isEmpty, location.onlyNamedFile else { throw StorageError("Invalid file locator.") }
            }
            let selectedRead = selection.map { choice in
                guard choice.skill != nil || !choice.documents.isEmpty, choice.selectedOnly != true,
                      choice.compatibleWithSelectedOnly, choice.workspaceSources?.isEmpty != false,
                      choice.approved.allSatisfy({ $0 == choice.skill || choice.documents.contains($0) }) else { return false }
                if let id = choice.skill, basis.lookupScope != .namedList || basis.bindings[id.uuidString] == nil { return false }
                return basis.target.provider.isLocal && !basis.approvedCloud && !basis.documents.isEmpty &&
                    Set(choice.documents.map(\.uuidString)).isSubset(of:Set(basis.documents.keys))
            } ?? false
            guard basis.recall == .excluded, basis.notes.isEmpty, basis.reference == nil,
                  selection == nil || selectedRead || ((basis.target.provider.isLocal || selection?.lookup == true) && selection?.documents.isEmpty == true &&
                        selection?.selectedOnly != true && selection?.skill == nil && selection?.workspaceSources?.isEmpty != false),
                  basis.documents.count <= (basis.lookupScope == .namedList ? 3 :
                    basis.lookupScope == .namedPair ? 2 : 1)
            else { throw StorageError("Invalid document restriction.") }
        }
        if let basis, basis.lookupScope?.canDiscover == false {
            guard basis.operationGrants == nil, basis.selectedConnectors == nil,
                  basis.workspaceRead?.hasSearchTargets != true,
                  Set(basis.documents.keys).isSubset(of:Set((selection?.documents ?? []).map(\.uuidString)))
            else { throw StorageError("Invalid lookup authorization.") }
        }
        if basis?.recall == .selectedOnly || selection?.selectedOnly == true {
            guard let basis, basis.recall == .selectedOnly, basis.notes.isEmpty,
                  basis.operationGrants == nil, basis.selectedConnectors == nil, basis.reference == nil,
                  basis.workspaceRead?.hasSearchTargets != true, selection?.compatibleWithSelectedOnly != false,
                  Set(basis.documents.keys).isSubset(of:Set((selection?.documents ?? []).map(\.uuidString))),
                  basis.attachmentDigest != nil || selection?.hasSelectedMaterial(attachments:false) == true
            else { throw StorageError("Invalid selected material authorization.") }
        }
        if selection?.analysisConnector != nil || selection?.reportCanvas != nil || basis?.displayWidgetStamp != nil {
            guard let basis, let selection, selection.acceptsReport(local: basis.target.provider.isLocal),
                  !basis.approvedCloud, sensitiveReply == nil, handoffDigest == nil,
                  basis.operationGrants == nil, basis.workspaceRead == nil, basis.selectedConnectors == nil,
                  (selection.analysisConnector == nil) == (basis.displayWidgetStamp == nil)
            else { throw StorageError("Invalid report authorization record.") }
        }
        if let digest = basis?.deviceDigest {
            guard let turn = deviceTurn, try TaskBasis.fingerprint(turn) == digest else {
                throw StorageError("Invalid device scope.")
            }
        }
        if let turn = deviceTurn {
            guard turn.id == taskID, turn.origin == deviceID, turn.chat == scope.chatID,
                  turn.cloud == basis?.approvedCloud, !turn.clarify || turn.target == nil else {
                throw StorageError("Invalid device scope.")
            }
        }
        let charged = lookupCount ?? 0
        guard charged >= 0, charged <= LookupLimits.callsPerRun || recordsContinuedPlanning else {
            throw StorageError("Invalid lookup count.")
        }
        if let projectWork {
            guard basisVersion == 2, basis != nil else { throw CheckpointError() }
            try projectWork.validateFormat()
        } else if basisVersion == 2 { throw CheckpointError() }
        switch (basisVersion, basis) {
        case (nil, nil): return // The old format has no task-specific source ceiling.
        case (1, let basis?), (2, let basis?), (3, let basis?), (4, let basis?), (5, let basis?), (6, let basis?), (7, let basis?), (8, let basis?), (9, let basis?), (10, let basis?), (11, let basis?), (12, let basis?), (13, let basis?), (14, let basis?):
            guard basis.target.id == modelID, basis.reviewer?.id == reviewModelID,
                  basis.target.window == contextLength, basis.automaticEpochs.count == scope.path.count,
                  basis.selectionDigest == (try TaskBasis.fingerprint(selection)),
                  (basis.reference != nil) == (selection?.reference != nil) else {
                throw StorageError("Invalid context authorization record.")
            }
        default: throw StorageError("Unsupported or incomplete context authorization record.")
        }
    }
}
