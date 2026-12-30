import AidesCore
import Foundation
import Vapor

private extension TurnSelection {
    var libraryChoice: Bool {
        guard skill != nil || !documents.isEmpty, selectedOnly != true, compatibleWithSelectedOnly,
              workspaceSources?.isEmpty != false else { return false }
        return approved.allSatisfy { $0 == skill || documents.contains($0) }
    }
}

/// Private, immutable upper bound. Fingerprints contain no document bytes,
/// preview text or credentials. Only a later plan can make an item necessary.
struct TaskBasis: Codable, Sendable {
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

    // A picked root is not permission to read every sibling. Recover the
    // exact spelling from the direct request, not the case-folded index.
    struct NamedFile: Codable, Sendable {
        private let digest: String
        private let gitPathDigest: String?
        let repositoryStatus: Bool
        var repositoryPages: [String: String]? = [:]

        // Only the explicitly picked Git diff operation has no folder list.
        // Qualifiers are not removed from ordinary Library document titles.
        init?(_ name: String, in text: String, folderNames: [String]? = nil) {
            let direct = RecallPolicy.direct(text, preservingNames: true)
            var title = name
            if let folderNames {
                if folderNames.count == 2, folderNames[0].lowercased() != folderNames[1].lowercased(),
                   direct.lowercased().contains(/^\s*(?:please )?compare\s+/) {
                    for pair in [folderNames, Array(folderNames.reversed())] {
                        let prefix = pair.joined(separator:" and ").lowercased() + " "
                        if name.hasPrefix(prefix) {
                            title = String(name.dropFirst(prefix.count))
                            break
                        }
                    }
                }
            } else if direct.lowercased().contains(/^\s*(?:please )?check\s+/),
                      let command = name.firstMatch(of: /^(?:the )?(?:repository )?(?:status and )?diff for\x20/) {
                title = String(name[command.range.upperBound...])
            }
            guard !direct.contains("/"), !direct.contains("\\"),
                  let range = direct.range(of: title, options: .caseInsensitive),
                  direct[range.upperBound...].range(of: title, options: .caseInsensitive) == nil else { return nil }
            let leaf = String(direct[range])
            guard (try? ComponentFilePin.validate(leaf)) != nil else { return nil }
            digest = Self.stamp(leaf)
            gitPathDigest = LocalImport.digest(Data(leaf.utf8))
            let instruction = direct.replacingCharacters(in: range, with: " ").lowercased()
            repositoryStatus = instruction.contains(/\bstatus\b|状态/) &&
                !instruction.contains(/\b(?:no|only|not|never|without|except|don['’]t)\b|别|不|勿|只|仅/)
        }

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
    // Absent on previously admitted tasks, even if their lookup flag was on.
    var subagentVersion: Int?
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
        if recall == .selectedOnly || lookupScope == .messageOnly || lookupScope?.named == true { return true }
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
    /// A solo preference still permits lookup planning. The only ordinary
    /// exception is a plain, approved cloud answer with no lookup or tool
    /// selection. Older and resumed tasks must also satisfy this predicate.
    var inputAudience: TurnOmission.Audience {
        if selection?.delivery != nil { return .separatelyReviewed }
        if let research = homeResearch {
            return research.sourceEpoch == nil ? .directAnswer : .separatelyReviewed
        }
        guard selection == nil || selection?.limitedToMessage == true,
              selection?.lookup != true, selection?.subagents != true,
              projectWork == nil, editIntent == nil,
              deviceTurn?.action == nil, deviceTurn?.target == nil, handoffDigest == nil,
              (lookupCount ?? 0) == 0, basis?.subagentVersion == nil,
              followUps?.isEmpty != false, sensitiveReply == nil, reviewModelID == nil
        else { return .ordinary }
        return .directAnswer
    }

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
        let temporary = RecallPolicy.limitedMaterial(message.text, supplied:supplied)
        let instruction = temporary ?? message.text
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
        let localOnly = standalone && local && !work.approvedCloud && selection == nil
        var intent = LookupIntent(instruction, hasPickedCopies:!copies.isEmpty, allowLocalCondition:localOnly)
        // A local pick does not erase a narrower list of named titles.
        // An open comparison still follows the ordinary lookup path.
        let selectedRead = local && !work.approvedCloud && selection?.libraryChoice == true &&
            (intent.conflictingNames || (!intent.filenames.isEmpty && intent.comparison != .otherMaterials))
        let selectedMethodRead = selectedRead && selection?.skill != nil
        let fileLookup = (selection == nil || selectedRead || ((local || selection?.lookup == true) && selection?.documents.isEmpty == true &&
            selection?.selectedOnly != true && selection?.skill == nil && selection?.workspaceSources?.isEmpty != false)) &&
            standalone
        let quotedChoice = fileLookup && intent.chooseLocalTitle(in:message.text, eligible:localOnly)
        // A library copy with a matching name cannot replace a required
        // selection or attachment that was never supplied.
        let restrictions = RecallDirections(message.text)
        let requestedRecall: RecallPolicy = temporary == nil ? RecallPolicy(message.text) : .selectedOnly
        let literal = fileLookup && (requestedRecall != .selectedOnly || quotedChoice) &&
            (intent.conflictingNames || !intent.filenames.isEmpty)
        // A projected comparison is meaningful only under the explicit
        // inline-only delegation grant. Never infer a grant from headings.
        let inlineComparison = standalone && !local && work.approvedCloud && homeResearch == nil &&
            selection?.subagents == true && selection?.permitsSubagents(local: false) == true &&
            selection?.skill == nil && approved.isEmpty && !supplied && temporary == nil
        var lookup = LookupScope(instruction, limitedToNames:literal,
                                 selectedMethod:selection?.skill != nil, selectedOnly:selection?.selectedOnly == true,
                                 timeLimitedMaterial:temporary != nil, hasMaterial:supplied,
                                 attachmentsOnly:attached && copies.isEmpty && selection?.workspaceSources?.isEmpty != false,
                                 inlineComparison:inlineComparison,
                                 reviewedPair:homeResearch?.sourceEpoch != nil && homeResearch?.delivery?.mode == .home)
        // An explicit bounded request for the one selected local list can
        // stand apart from a quotation. Recheck the whole source policy
        // and keep all unrelated discovery closed.
        var listOnly = false
        var listNames = [String: [UUID]]()
        if lookup == .messageOnly || lookup == .noDiscovery, fileLookup, !literal, local, !work.approvedCloud,
           selection?.lookup == true, selection?.limitedToMessage != true, selection?.selectedOnly != true,
           requestedRecall == .standard, !intent.supplied, !intent.documents, !intent.methods,
           !intent.unparsedTitle, !intent.suspended, intent.excluded.isEmpty,
           approved.count == 1, let id = approved.first,
           let binding = state.bindings?.first(where: { $0.id == id && $0.area == scope.areaID && $0.enabled }),
           state.componentsAllowed(binding), state.bindingInTime(id),
           binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }),
           let package = state.installed?[binding.component], state.components.settings[id]?["connection"] == nil,
           let available = try? ComponentContextRead.available(binding, package: package, state: state, basis: nil, offset: 0),
           available.count == 1, let action = available.first, action.effects == "read", !action.mutatingAction,
           ReadConditions.pagedList(action) {
            let bounds = ReadConditions(instruction, operations: available, singleList: true)
            let directives = bounds.excludedLabel == nil ? instruction : ReadConditions.separatingContrast(instruction)
            if bounds.restatedPage || bounds.excludedLabel != nil, !bounds.forbidden, !bounds.prior, !bounds.method,
               bounds.scope == approved, LookupScope(directives, explicitListRead:true) == .standard {
                if let other = bounds.excludedLabel {
                    listNames[action.component.lowercased()] = []
                    listNames[other] = []
                }
                listOnly = true
                lookup = .noMethods
            }
        }
        if !intent.excluded.isEmpty || intent.unparsedTitle {
            // Required material cannot be silently removed. A provider
            // approval never overrides the user's current exclusion.
            if state.pendingChatAttachments?[taskID]?.files.contains(where: { intent.excludes($0.name.lowercased()) }) == true ||
                (!copies.isEmpty && state.documents?.contains(where: { copies.contains($0.id) && intent.excludes($0.name.lowercased()) }) == true) {
                throw Abort(.badRequest, reason:"Remove conflicting sources or clarify which materials to use.")
            }
            if !literal, lookup.canDiscover, supplied || selection?.lookup == true {
                lookup = lookup.permitsMethod ? .noDiscovery : .messageOnly
            }
        }
        if temporary != nil, lookup == .standard { lookup = .noDiscovery }
        if temporary != nil, lookup == .noDocuments { lookup = .messageOnly }
        if restrictions.currentOnly || selection?.limitedToMessage == true || intent.suspended { lookup = .messageOnly }
        if intent.supplied, !intent.documents, !intent.methods, selection == nil, lookup == .standard,
           state.pendingChatAttachments?[taskID] == nil { lookup = .messageOnly }
        // Resolve a restrictive request against names only. Never use the
        // forbidden clause, an index hit, or a model proposal to expand it.
        var namedIDs = Set<UUID>()
        var location: WorkspaceReadBasis?
        var namedFile: TaskBasis.NamedFile?
        var requestedMethod = lookup.permitsMethod ? intent.namedMethod : nil
        if literal, intent.methodLeadsRead || selectedMethodRead {
            // A selected method need not be named again. If it is, the
            // name and ID must identify the same valid binding.
            let methods = (state.bindings ?? []).filter { binding in
                binding.kind == .skill && binding.area == scope.areaID &&
                    (binding.entry.lowercased() == requestedMethod || (selectedMethodRead && requestedMethod == nil)) &&
                    (!selectedMethodRead || binding.id == selection?.skill) &&
                    (binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }))
            }
            if !lookup.permitsMethod || !local || work.approvedCloud || methods.count != 1 ||
                !methods.allSatisfy({ $0.enabled && (selectedMethodRead || !$0.manual) &&
                    state.componentsAllowed($0) && state.bindingInTime($0.id) }) {
                lookup = .messageOnly
            } else {
                requestedMethod = methods.first?.entry.lowercased()
            }
        }
        if lookup.canDiscover, literal {
            // Resolve each positive name against the same area and project before
            // forming any menu. No guessing from the eligible subset, negative
            // clauses, method or a later planner search. Ambiguity fails closed.
            let includePick = selectedRead && intent.comparison == .selected
            let withMethod = selectedMethodRead || (intent.methodLeadsRead && requestedMethod != nil)
            lookup = intent.filenames.count > 1 || withMethod || includePick ? .namedList : .namedDocument
            // A picked connector isn't a Library copy. Do not substitute a
            // same-named copy when a folder is unavailable or was revoked.
            let picked = !selectedRead && !approved.isEmpty && !approved.isSubset(of: Set((state.documents ?? []).map(\.id)))
            if picked {
                if local, !work.approvedCloud, !intent.conflictingNames, intent.unsplitNames.isEmpty, intent.namedMethod == nil,
                   intent.filenames.count == 1, let name = intent.filenames.first {
                    let settings = approved.compactMap { state.components.settings[$0] }
                    let git = approved.count == 1 && settings.first?["directoryID"] != nil &&
                        settings.first?["operations"]?.strings.contains("diff") == true
                    let labels = settings.compactMap { $0["name"]?.text }
                    namedFile = TaskBasis.NamedFile(name, in: message.text,
                        folderNames: git ? nil : (labels.count == approved.count ? labels : []))
                }
            } else if !intent.conflictingNames && intent.filenames.count <= LookupLimits.prefetchReads {
                // A title that literally contains the conjunction or project
                // qualifier makes the split ambiguous. Never choose by access
                // level, substitute another directory, or use a suffix match.
                let names = intent.filenames.union(intent.unsplitNames)
                let matches = (state.documents ?? []).filter { doc in
                    names.contains(doc.name.lowercased()) && state.bindings?.contains(where:{
                        $0.id == doc.binding && $0.area == scope.areaID &&
                        ($0.projects.isEmpty || $0.projects.contains(where: { $0 == scope.projectID }))
                    }) == true
                }
                if local, !work.approvedCloud, selection == nil, intent.filenames.count == 1,
                   intent.unsplitNames.isEmpty, let name = intent.filenames.first {
                    location = try WorkspaceReadBasis(locating:name,question:message.text,in:state)
                }
                if location == nil, matches.count == intent.filenames.count,
                   Set(matches.map { $0.name.lowercased() }) == intent.filenames,
                   matches.allSatisfy({ intent.acceptsTitle($0.name) }),
                   local || matches.allSatisfy({ selection?.approved.contains($0.id) == true }) {
                    namedIDs = Set(matches.map(\.id))
                    if includePick { namedIDs.formUnion(copies) }
                }
            }
        } else if lookup == .standard, selection == nil, let label = LookupScope.fileSubject(message.text) {
            let matches = (state.documents ?? []).filter { document in
                let stem = (document.name.lowercased() as NSString).deletingPathExtension
                return (document.name.lowercased() == label || stem == label) &&
                    state.bindings?.contains(where:{ $0.id == document.binding && $0.area == scope.areaID &&
                        ($0.projects.isEmpty || $0.projects.contains(where: { $0 == scope.projectID })) }) == true
            }
            if !matches.isEmpty || label.range(of:#"(?:报告|文档|文件)|\b(?:file|document|report)\b|\.[a-z0-9]{1,6}$"#,options:.regularExpression) != nil {
                lookup = .namedDocument
                if local, matches.count == 1 { namedIDs.insert(matches[0].id) }
            }
        }
        // Check unresolved delivery boundaries before reporting a conflicting
        // selection. A precise ordinal in one clause cannot settle a second
        // request to withhold an unidentified passage.
        if !local, let index = chat.messages.firstIndex(where: { $0.id == origin }),
           let issue = TurnOmission.cloudIssue(message.text, prior: chat.messages[..<index],
                                               messageOnly: lookup == .messageOnly, audience: inputAudience,
                                               reviewedMessageOnly: selection?.limitedToMessage == true) {
            throw Abort(.badRequest, reason: issue)
        }
        // A turn-specific veto is not permanent forgetting. An unscoped
        // workspace search or a message-derived note could reintroduce the
        // excluded pair before ChatHistory gets to check it.
        let omitTurns = TurnOmission(message.text) != nil
        if omitTurns {
            guard selection?.reference == nil, selection?.workspaceSources?.contains(where: {
                $0.kind == .message || $0.kind == .memory
            }) != true else {
                throw Abort(.badRequest, reason:"Remove the prior source or clarify which material to use.")
            }
            if lookup.canDiscover && !lookup.named { lookup = .noToolsOrMethods }
        }
        if restrictions.currentOnly { lookup = .messageOnly }
        let reviewedMessages = try reviewedChatGrant(restrictions, state: state)
        let adjacent = localOnly && !omitTurns && lookup == .standard && requestedRecall == .excluded &&
            restrictions.asksForPreviousField(message.text)
        if restrictions.requiresRange && lookup != .messageOnly && reviewedMessages == nil {
            guard adjacent else {
                throw Abort(.badRequest, reason: local ? Self.localRangeNotice : TurnOmission.boundedRangeNotice)
            }
            lookup = .noToolsOrMethods
        }
        if reviewedMessages != nil {
            guard !local, !omitTurns, !lookup.named, lookup != .messageOnly,
                  requestedRecall == .excluded, !listOnly, standalone else { throw Abort(.badRequest) }
            lookup = .noDiscovery
        } else if restrictions.exclusiveRecall {
            guard !supplied, selection?.skill == nil, selection?.workspaceSources?.isEmpty != false,
                  !lookup.named, homeResearch == nil, selection?.reference == nil else {
                throw Abort(.badRequest, reason: "Review the selected sources for this message.")
            }
            if lookup.canDiscover { lookup = .noToolsOrMethods }
        }
        let comparison = homeResearch?.sourceEpoch != nil
        if comparison {
            guard lookup.canDiscover || lookup == .noDiscovery else { throw Abort(.badRequest) }
            lookup = .noDiscovery
        }
        // A scoped comparison has its own bounded planner. No tool,
        // preference, catalog, attachment, reference or history is eligible.
        if let delivery = selection?.delivery {
            guard selection?.scopedComparisonOnly == true, homeResearch == nil, standalone,
                  !lookup.named, namedFile == nil, !supplied, !listOnly,
                  delivery.permitsInline(message.text, local: local)
            else { throw Abort(.badRequest, reason: TurnOmission.audienceNotice) }
            lookup = .messageOnly
        }
        let pickedFolders = namedFile != nil
        let messageOnly = lookup == .messageOnly || lookup.named || listOnly
        let recall: RecallPolicy = selection?.selectedOnly == true ? .selectedOnly :
            (messageOnly ? .excluded : requestedRecall)
        if recall.excludesHistory, reviewedMessages == nil, selection?.reference != nil ||
            selection?.workspaceSources?.contains(where: { $0.kind == .memory || $0.kind == .message }) == true {
            throw Abort(.badRequest, reason:"Remove the prior source or clarify which material to use.")
        }
        let report = selection?.analysisConnector != nil || selection?.reportCanvas != nil
        let exclusive = recall == .selectedOnly
        let sourceLimits = RecallSources(restrictions, recall: recall, isolated: messageOnly)
        let sources = selection?.workspaceSources ?? []
        let resolvedSelection = selectedRead && lookup.named && !namedIDs.isEmpty &&
            namedIDs.count <= LookupLimits.prefetchReads && copies.isSubset(of:namedIDs)
        if selectedRead, literal, !resolvedSelection {
            throw Abort(.badRequest, reason:"Remove conflicting sources or clarify which materials to use.")
        }
        let allowDocuments = !listOnly && (intent.documents || lookup.named || selection?.lookup == true)
        if !lookup.canDiscover || lookup.named {
            guard sensitiveReply == nil, work.handoffID == nil, projectWork == nil, editIntent == nil,
                  selection?.record == nil, selection?.analysisDocuments == nil, selection?.analysisConnector == nil,
                  selection?.canvasSummary == nil, selection?.canvasRevision == nil, selection?.reportCanvas == nil,
                  sources.isEmpty || lookup == .noDiscovery,
                  lookup != .noDocuments || copies.isEmpty,
                  !messageOnly || ((copies.isEmpty || resolvedSelection) && !exclusive && state.pendingChatAttachments?[taskID] == nil)
            else { throw Abort(.badRequest, reason:"Remove conflicting sources or clarify which materials to use.") }
        }
        if !lookup.permitsMethod, selection?.skill != nil {
            throw Abort(.badRequest, reason:"Remove the selected skill or clarify which method to use.")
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
        // Recover the passage without turning its title into a note query.
        let priorText = lookup == .noToolsOrMethods && LookupScope.priorTextClause(in: instruction) != nil
        for note in state.context.notes.values where !priorText && scope.path.contains(note.scope) &&
            (!omitTurns || note.source == nil) &&
            sourceLimits.permits(note) && (!restrictions.projectFactsOnly || note.scope == scope.projectID.map(ContextScope.project)) &&
            note.availableForRead(through: cutoff) &&
            (local || (note.eligible && approved.contains(note.id))) {
            notes[note.id.uuidString] = try TaskBasis.fingerprint(note)
        }
        // Greetings never enter lookup. Do not hash the full installation set
        // to grant capabilities this turn cannot use.
        let skipCatalog = adjacent || reviewedMessages != nil || comparison || lookup == .messageOnly || (selection == nil && TurnSession.isGreeting(message.text))
        for binding in skipCatalog ? [] : state.bindings ?? [] where binding.enabled && state.componentsAllowed(binding) && state.bindingInTime(binding.id) && binding.area == scope.areaID &&
            (binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID })) {
            // A contrast can only narrow one explicit grant. Check exact
            // titles in this same eligible set without opening the other
            // list or including its package or operation in the basis.
            if !listNames.isEmpty, binding.kind == .connector, !binding.manual || approved.contains(binding.id),
               let settings = state.components.settings[binding.id], settings["connection"] == nil,
               settings["operations"]?.strings.isEmpty == false,
               let name = (settings["name"]?.stringValue ?? state.installed?[binding.component]?.manifest.name)?.lowercased(),
               let matches = listNames[name], matches.count < 2,
               approved.contains(binding.id) || !LocalDatasetUse.applies(binding, in: state) {
                // An ambiguous or shared dataset cannot establish separation.
                let datasets = ServerState.datasetIDs(settings)
                if datasets.count == 1, let id = datasets.first, state.components.datasets[id]?.area == binding.area {
                    listNames[name]?.append(id)
                }
            }
            if listOnly && !approved.contains(binding.id) { continue }
            // A method may need a connector installed. Its presence grants
            // neither operation access nor permission to search sibling copies.
            if binding.kind == .skill && !lookup.permitsMethod { continue }
            if binding.kind == .skill && selection?.skill != binding.id && !intent.methods && selection?.lookup != true { continue }
            if pickedFolders {
                // A verified Git receipt may link to its own existing View.
                // Navigation stamps never enter the Agent operation catalog.
                if binding.kind == .view, let id = state.components.settings[binding.id]?["connector"]?.uuid,
                   approved.contains(id), state.components.settings[id]?["directoryID"] != nil,
                   (try? state.pageConnector(binding).id) == id {
                    namedFile?.repositoryPages?[binding.id.uuidString] = try TaskBasis.fingerprint(binding)
                    continue
                }
                guard binding.kind == .connector, approved.contains(binding.id),
                      let settings = state.components.settings[binding.id], settings["connection"] == nil,
                      settings["fileGrants"]?["source"] != nil || settings["directoryID"] != nil else { continue }
            } else if lookup.named {
                if binding.kind == .skill {
                    guard !namedIDs.isEmpty, binding.entry.lowercased() == requestedMethod,
                          !selectedMethodRead || binding.id == selection?.skill else { continue }
                } else {
                    guard binding.kind == .connector, state.documents?.contains(where:{
                        namedIDs.contains($0.id) && $0.binding == binding.id
                    }) == true else { continue }
                }
            } else if exclusive || !lookup.canDiscover {
                switch binding.kind {
                case .skill: guard selection?.skill == binding.id else { continue }
                case .connector:
                    guard selection?.skill != nil || state.documents?.contains(where: {
                        $0.binding == binding.id && copies.contains($0.id)
                    }) == true else { continue }
                default: continue
                }
            }
            guard let package = state.installed?[binding.component] else { continue }
            if packages[binding.component] == nil {
                packages[binding.component] = try TaskBasis.fingerprint(package)
            }
            bindings[binding.id.uuidString] = try TaskBasis.fingerprint(binding)
            if !exclusive, lookup.canDiscover, !lookup.named || pickedFolders, !report, binding.kind == .connector, let settings = state.components.settings[binding.id],
               local || (binding.eligible && selection?.lookup == true && approved.contains(binding.id)) {
                if approved.contains(binding.id) { selected.append(binding.id) }
                grants[binding.id.uuidString] = try state.agentGrant(binding, settings)
            }
        }
        if !listNames.isEmpty, listNames.values.contains(where: { $0.count != 1 }) ||
            Set(listNames.values.joined()).count != 2 {
            lookup = .messageOnly
            bindings.removeAll()
            packages.removeAll()
            grants.removeAll()
            selected.removeAll()
        }
        if pickedFolders && Set(selected) != approved {
            throw Abort(.conflict, reason:"Check folder permissions and select the sources again.")
        }
        let connectors = Set((state.bindings ?? []).filter {
            $0.kind == .connector && bindings[$0.id.uuidString] != nil && (local || $0.eligible)
        }.map(\.id))
        for binding in state.bindings ?? [] where connectors.contains(binding.id) {
            for doc in state.contextDocuments(binding,local:local) where (!report && local) || approved.contains(doc.id) {
                if lookup.named && !namedIDs.contains(doc.id) { continue }
                if !allowDocuments && !copies.contains(doc.id) && !report { continue }
                if (exclusive || !lookup.canDiscover) && !copies.contains(doc.id) { continue }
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
        let refiner = state.app.models.first { $0.id == state.refinementModelID }.map(TaskBasis.Model.init)
        basisVersion = authorizationVersion
        basis = TaskBasis(target: .init(model), method: state.app.cloudConnection(for: model)?.method,
            reviewer: reviewer, refiner: refiner, refinementEpoch: state.refinementEpoch,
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
        basis?.lookupScope = lookup
        basis?.namedFile = namedFile
        basis?.workspaceRead = location
        if !allowDocuments { basis?.suppressAutomaticDocuments = true }
        basis?.recall = recall
        basis?.scopedRecall = true
        if restrictions.excludesRecall || restrictions.prohibitSave {
            basis?.sourceLimits = sourceLimits
        }
        if let reviewedMessages {
            basis?.workspaceRead = reviewedMessages
        } else if comparison {
            let reviewed = try WorkspaceReadBasis(research: sources, revision: cutoff)
            basis?.workspaceRead = reviewed
            let digest = try homeResearch?.subagentDigest(self)
            basis?.researchSubagentDigest = digest
        } else if !skipCatalog, !listOnly, !report, !lookup.named, (!exclusive && lookup.canDiscover) || !sources.isEmpty, sensitiveReply == nil, work.handoffID == nil, projectWork == nil,
           selection?.analysisDocuments == nil, selection?.canvasSummary == nil, selection?.canvasRevision == nil,
           local || selection?.lookup == true || selection?.workspaceSources != nil ||
            (try? AreaHandoffIntent.parse(message.text, areas: state.app.areas)) != nil {
            let workspaceRead = try WorkspaceReadBasis(in: state, scope: scope, local: local,
                cloudLookup: work.approvedCloud && selection?.lookup == true, recall: !recall.excludesHistory,
                selectedKinds: exclusive || !lookup.canDiscover ? Set(sources.map(\.kind)) : nil,
                selectedSources: sources, automaticDocuments:allowDocuments || sources.contains(where:{ $0.kind == .document }))
            basis?.workspaceRead = workspaceRead
        }
        for source in selection?.workspaceSources ?? [] {
            try state.validateWorkspaceSource(source, for: self)
            // Search selections use signed locations, not selection.documents.
            // Only compare titles after verifying the exact workspace copy.
            if source.kind == .document, !intent.excluded.isEmpty,
               let doc = state.documents?.first(where: { $0.id == source.id }), intent.excludes(doc.name.lowercased()) {
                throw Abort(.badRequest, reason:"Remove conflicting sources or clarify which materials to use.")
            }
        }
        try freezeSubagents(message: message)
        if adjacent {
            guard let digest = adjacentDigest(in: chat, state: state) else {
                throw Abort(.badRequest, reason: Self.localRangeNotice)
            }
            basis?.adjacentReplyDigest = digest
        }
    }

    func validateFormat() throws {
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
                guard choice.libraryChoice else { return false }
                if let id = choice.skill, basis.lookupScope != .namedList || basis.bindings[id.uuidString] == nil { return false }
                return basis.target.provider.isLocal && !basis.approvedCloud && !basis.documents.isEmpty &&
                    Set(choice.documents.map(\.uuidString)).isSubset(of:Set(basis.documents.keys))
            } ?? false
            guard basis.recall == .excluded, basis.notes.isEmpty, basis.reference == nil,
                  selection == nil || selectedRead || ((basis.target.provider.isLocal || selection?.lookup == true) && selection?.documents.isEmpty == true &&
                        selection?.selectedOnly != true && selection?.skill == nil && selection?.workspaceSources?.isEmpty != false),
                  basis.documents.count <= (basis.lookupScope == .namedList ? LookupLimits.prefetchReads :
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
        guard (0...LookupLimits.callsPerRun).contains(lookupCount ?? 0) else {
            throw StorageError("Invalid lookup count.")
        }
        if let projectWork {
            guard basisVersion == 2, basis != nil else { throw CheckpointError() }
            try projectWork.validateFormat()
        } else if basisVersion == 2 { throw CheckpointError() }
        switch (basisVersion, basis) {
        case (nil, nil): return // The old format has no task-specific source ceiling.
        case (1, let basis?), (2, let basis?), (3, let basis?), (4, let basis?), (5, let basis?), (6, let basis?), (7, let basis?), (8, let basis?), (9, let basis?), (10, let basis?), (11, let basis?), (12, let basis?), (13, let basis?):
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
