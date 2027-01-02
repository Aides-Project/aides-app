import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing
import Vapor

/// Opt-in synthetic replay. No provider, device key, or model outside the temporary host.
struct SubscriptionHistoryReplayTests {
    // Compare only a header proved by the host offer in this exact plan.
    // Never search the user question or accept a nonce supplied by a receiver.
    private struct HeaderCheck {
        let count: Int
        let nonce: String?
        let masked: String?

        init(_ text: String, issued header: String?) {
            let marker = PresentationHeader.marker
            let pieces = text.components(separatedBy: marker)
            count = pieces.count - 1
            let start = marker + "1 "
            guard count == 1, let header, header.hasPrefix(start),
                  let id = UUID(uuidString: String(header.dropFirst(start.count))),
                  header == start + id.uuidString.lowercased(),
                  let range = text.range(of: "\n" + header + "\n", options: .literal) else {
                nonce = nil
                masked = nil
                return
            }
            nonce = id.uuidString
            masked = text.replacingCharacters(in: range, with: "\n" + start + String(repeating: "0", count: 36) + "\n")
        }

        func sameApartFromIssuedHeader(_ other: Self) -> Bool {
            guard let masked, let right = other.masked else { return false }
            return masked.utf8.elementsEqual(right.utf8)
        }
    }

    @Test func headerComparisonDoesNotTrustUserTextOrChangedInstructions() {
        let a = PresentationHeader().line, b = PresentationHeader().line
        func check(_ header: String, _ issued: String?, _ rule: String = "Use the original order.") -> HeaderCheck {
            .init("Instructions\n" + header + "\n" + rule, issued: issued)
        }
        let left = check(a, a)
        #expect(left.sameApartFromIssuedHeader(check(b, b)))
        #expect(!left.sameApartFromIssuedHeader(check(b, a)))
        #expect(!left.sameApartFromIssuedHeader(check(b, b, "Use reverse order.")))
        #expect(!left.sameApartFromIssuedHeader(check(a + "\n" + b, a)))
        #expect(!left.sameApartFromIssuedHeader(check(a, nil)))
        #expect(HeaderCheck("Plain answer", issued: nil).count == 0)
        #expect(HeaderCheck("Plain answer", issued: nil).masked == nil)
    }

    private enum Invalid: Error { case input, window, seed, route, payload }
    struct Story: Decodable, Sendable {
        enum ID: Decodable, Hashable, Sendable {
            case number(Int), label(String)
            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let n = try? value.decode(Int.self) { self = .number(n) }
                else { self = .label(try value.decode(String.self)) }
            }
            var json: Any {
                switch self {
                case .number(let n): return n
                case .label(let s): return s
                }
            }
        }
        let id: ID
        let turns: [[String]]
        let ask: String
        let peer: Bool?
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SUBSCRIPTION_HISTORY_CASES"] != nil))
    func batch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AIDES_SUBSCRIPTION_HISTORY_CASES"],
              let out = env["AIDES_SUBSCRIPTION_HISTORY_OUTPUT"] else { throw Invalid.input }
        let variants = [16384, 32768, 65536, 131072]
        let windows = try env["AIDES_SUBSCRIPTION_HISTORY_WINDOWS"]?.components(separatedBy: ",").map {
            guard let n = Int($0), variants.contains(n) else { throw Invalid.window }
            return n
        } ?? [32768, 65536, 131072]
        let cases = try JSONDecoder().decode([Story].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard !cases.isEmpty, Set(cases.map(\.id)).count == cases.count,
              Set(windows).count == windows.count else { throw Invalid.input }
        let fd = open(out, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Invalid.input }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        for (index, story) in cases.enumerated() {
            var interval: Range<Int>?
            if let spec = env["AIDES_SUBSCRIPTION_INTERVAL"] {
                let parts = spec == "all" ? ["0", String(story.turns.count)] : spec.components(separatedBy: ":")
                guard parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]),
                      start >= 0, start < end, end <= story.turns.count else { throw Invalid.input }
                interval = start..<end
            }
            // Synthetic opt-in only. 0:2 requests four separate, ordinary
            // message references through the existing signed search path.
            // The range permission cannot be used as a reference ticket.
            var references: Range<Int>?
            if let spec = env["AIDES_SUBSCRIPTION_REFERENCE_TURNS"] {
                let fields = spec.components(separatedBy: ":")
                guard interval == nil, env["AIDES_SUBSCRIPTION_REVIEW"] == nil,
                      env["AIDES_SUBSCRIPTION_HISTORY_LOOKUP"] != "1",
                      fields.count == 2, let start = Int(fields[0]), let end = Int(fields[1]),
                      start >= 0, start < end, end <= story.turns.count, end - start <= 4
                else { throw Invalid.input }
                references = start..<end
            }
            let confirmStart = env["AIDES_SUBSCRIPTION_CONFIRM_START"] == "1"
            guard !confirmStart || interval?.lowerBound == 0 else { throw Invalid.input }
            for window in windows {
                try Task.checkCancellation()
                let data = try await replay(story, window: window, text: env["AIDES_SUBSCRIPTION_HISTORY_TEXT"] == "1",
                                            lookup: env["AIDES_SUBSCRIPTION_HISTORY_LOOKUP"] == "1", interval: interval,
                                            auditEdits: env["AIDES_SUBSCRIPTION_HISTORY_MEMORY_AUDIT"] == "1",
                                            referenceTurns: references, confirmStart: confirmStart)
                try file.write(contentsOf: data)
                try file.write(contentsOf: Data([10]))
                if (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["ok"] as? Bool != true {
                    Issue.record("Subscription history replay failed at case \(index), window \(window)")
                }
            }
        }
    }

    private struct Reviewed: Decodable {
        let position: Int
        let query: String
    }

    /// Synthetic manual selection. A position alone cannot mint a source.
    /// Use an actual page search and require an exact, cloud-eligible hit.
    private func reviewedSelection(in state: ServerState, chatID: UUID, device: UUID,
                                   model: ModelProfile, registry: ComponentRegistry,
                                   picks: [Reviewed]? = nil, referenceTurns: Range<Int>? = nil) async throws -> TurnSelection? {
        let selected: [Reviewed]
        if let referenceTurns {
            guard picks == nil, let chat = state.app.chats.first(where: { $0.id == chatID }),
                  referenceTurns.upperBound * 2 <= chat.messages.count else { throw Invalid.input }
            selected = try ((2 * referenceTurns.lowerBound)..<(2 * referenceTurns.upperBound)).map { position in
                let message = chat.messages[position]
                guard ReviewedInterval.supports(message, as: position.isMultiple(of: 2) ? .user : .assistant)
                else { throw Invalid.input }
                return Reviewed(position: position, query: String(message.text.prefix(20)))
            }
        } else if let picks {
            selected = picks
        } else {
            guard let path = ProcessInfo.processInfo.environment["AIDES_SUBSCRIPTION_REVIEW"] else { return nil }
            selected = try JSONDecoder().decode([Reviewed].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        guard (1...8).contains(selected.count), Set(selected.map(\.position)).count == selected.count,
              let workspace = state.workspaceID,
              let chat = state.app.chats.first(where: { $0.id == chatID }) else { throw Invalid.input }
        let draft = OptionsRequest(chat)
        let gateway = OperationGateway(registry: registry)
        var sources: [WorkspaceSource] = []
        for pick in selected {
            guard chat.messages.indices.contains(pick.position) else { throw Invalid.input }
            let query = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: pick.query, kind: .message)
            let result = try await gateway.searchWorkspace(query, caller: .page(device: device, draft: draft), in: state)
            let id = chat.messages[pick.position].id
            guard let hit = result.hits.first(where: { $0.source.chat == chatID && $0.source.id == id }),
                  hit.source.kind == .message, !hit.source.localOnly else { throw Invalid.route }
            sources.append(hit.source)
        }
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = model.id
        selection.connectionID = model.connectionID
        selection.credentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
        selection.workspaceSources = sources
        return selection
    }

    private static func message(_ text: String, route: ChatModelRoute, selection: TurnSelection? = nil) -> NewMessage {
        NewMessage(text: text, modelID: route.modelID, approveCloud: true, cloudPreferenceRevision: nil,
                   computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                   selection: selection, expectedRoute: route)
    }

    // Fixed past answers, no historical provider traffic. Preserve paired-device admission,
    // frozen recipient, accepted message, owned attempt, call receipt and visibility revision.
    static func seed(_ turns: [[String]], in service: AidesService, chat: UUID, owner: UUID,
                             route: ChatModelRoute, model: ModelProfile) async throws {
        try await service.store.update { state in
            guard let index = state.app.chats.firstIndex(where: { $0.id == chat }),
                  route.available(in: state.app), model.kind == .chatGPT || model.kind == .openAI else { throw Invalid.route }
            for pair in turns {
                try Task.checkCancellation()
                guard pair.count == 2, !pair[1].isEmpty else { throw Invalid.input }
                let user = try AidesService.required(pair[0], max: 20_000)
                try CloudBoundary.validate(user)
                try CloudBoundary.validate(pair[1])
                let input = Self.message(user, route: route)
                let msg = Message(user, role: .user)
                let scope = try state.resolve(state.app.chats[index])
                state.app.chats[index].messages.append(msg)
                state.app.chats[index].modelID = model.id
                try state.enqueueMessage(msg, input: input, replyID: UUID(), deviceID: owner,
                                         scope: scope, model: model, hostInfo: service.host.deviceDescription)
                state.revise()
                guard let claim = try state.claimReply(), claim.origin == msg.id, claim.run.approvedCloud
                else { throw Invalid.seed }
                let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
                let result = CallResult(id: UUID(), output: .init(text: pair[1], inputTokens: nil, outputTokens: nil))
                try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
                state.context.calls[result.id]?.dispatchedAt = .now
                var trace = ContextTrace()
                trace.calls = 1
                trace.approved = true
                try state.completeReply(claim, model: model, result: result, trace: trace, history: base.history)
            }
        }
    }

    enum RangeEvent: String, Decodable, Sendable {
        case normal, reopen, revokeAfterReview, revokeQueued
    }

    #if DEBUG
    func compareRange(_ row: Story, window: Int, interval: Range<Int>?, event: RangeEvent) async throws -> Data {
        guard row.peer == true, event == .normal || interval != nil else { throw Invalid.input }
        return try await replay(row, window: window, text: false, interval: interval, rangeTrial: event)
    }
    #endif

    private func replay(_ row: Story, window: Int, text: Bool, lookup: Bool = false, interval: Range<Int>? = nil, testSkippedPreview: Bool = false, messageOnly: Bool = false, picks: [Reviewed]? = nil,
                        auditEdits: Bool = false, referenceTurns: Range<Int>? = nil,
                        confirmStart: Bool = false, rangeTrial: RangeEvent? = nil) async throws -> Data {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = ContinuousClock.now
        var result: [String: Any] = ["id": row.id.json, "window": window, "peer": row.peer ?? false, "ok": false]
        var stage = "fixture"
        do {
            let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                              "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path],
                                deviceDescription: .init(family: .mini))
            var service = try await SubscriptionBudgetTests.subscriptionHost(host) {
                #","context_window":\#(window)"#
            }
            let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
            let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
            let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
            guard let connection = model.connectionID, let usable = model.contextLength else { throw Invalid.route }
            let app = try await service.enableCloudConnection(connection, deviceID: owner)
            guard let route = ChatModelRoute(model, in: app) else { throw Invalid.route }
            let lookupBudget = ContextBudget(model: model, purpose: .lookup).limit
            let reply = ContextBudget(model: model, purpose: .reply)
            result["usable"] = usable
            result["lookupLimit"] = lookupBudget
            result["lookupCapped"] = lookupBudget == 31_744
            result["replyLimit"] = reply.limit
            let created = try await service.createChat(
                .init(title: "Replay", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
            guard let id = created.chats.first?.id else { throw Invalid.route }
            stage = "seed"
            try await HistoryClassification.$current.withValue(HistoryClassification()) {
                try await Self.seed(row.turns, in: service, chat: id, owner: owner, route: route, model: model)
            }
            stage = "reviewSelection"
            let registry = ComponentRegistry(workspace: host.directory)
            let device = row.peer == true ? peer : owner
            var reviewed = try await reviewedSelection(in: await service.store.snapshot(), chatID: id,
                                                       device: device, model: model, registry: registry, picks: picks, referenceTurns: referenceTurns)
            if let interval {
                if rangeTrial != nil { stage = "constructInterval" }
                let snapshot = await service.store.snapshot()
                guard reviewed == nil, let chat = snapshot.app.chats.first(where: { $0.id == id }),
                      interval.lowerBound >= 0, interval.upperBound <= row.turns.count,
                      let range = ReviewedInterval(chat: chat, messages:
                        chat.messages[(interval.lowerBound * 2)..<(interval.upperBound * 2)], route: route, confirmStart:confirmStart)
                else { throw Invalid.input }
                var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
                selection.modelID = model.id
                selection.connectionID = connection
                selection.credentialRevision = route.credentialRevision
                selection.reviewedInterval = range
                var draft = OptionsRequest(chat)
                draft.reviewInterval = range
                let checked = try AppJSON.decoder().decode(OptionsRequest.self, from: AppJSON.encoder().encode(draft))
                if rangeTrial != nil { stage = "signInterval" }
                do {
                    selection.workspaceSources = try snapshot.reviewInterval(checked, device: device)
                } catch let error as Abort where error.status == .payloadTooLarge {
                    result["previewLimit"] = true
                    // Negative control only. Prove that bypassing the preview
                    // cannot force the actual host to send a shorter interval.
                    guard testSkippedPreview else { throw Invalid.input }
                    selection.workspaceSources = try MemoryWorkspaceAdapter().reviewedSources(range, device: device, state: snapshot)
                }
                if confirmStart {
                    guard range.confirmedStart == true, selection.validIntervalPicks,
                          selection.workspaceSources?.first?.confirmedChatStart == true else { throw Invalid.route }
                    var altered = try #require(selection.workspaceSources?.first)
                    altered.confirmedChatStart = nil
                    guard (try? snapshot.validateWorkspaceSource(altered)) == nil else { throw Invalid.route }
                }
                if range.shortSelection || confirmStart {
                    guard let chat = snapshot.app.chats.first(where: { $0.id == id }),
                          let addresses = selection.workspaceSources, !addresses.isEmpty else { throw Invalid.input }
                    try snapshot.validateSelection(selection, chat: chat, model: model)
                    var downgraded = selection
                    downgraded.reviewedInterval = nil
                    guard (try? snapshot.validateSelection(downgraded, chat:chat, model:model)) == nil else { throw Invalid.route }
                    for var old in addresses {
                        old.intervalOnly = nil
                        guard (try? snapshot.validateWorkspaceSource(old)) == nil else { throw Invalid.route }
                    }
                    result["ordinaryDowngradeRefused"] = true
                }
                reviewed = selection
                #if DEBUG
                if let rangeTrial {
                    guard !lookup, device == peer, selection.validIntervalPicks,
                          checked.reviewInterval == range else { throw Invalid.route }
                    result["signedPositions"] = (selection.workspaceSources ?? []).compactMap { address in
                        chat.messages.firstIndex { $0.id == address.id }
                    }
                    if rangeTrial == .revokeAfterReview {
                        stage = "revokeAfterReview"
                        _ = try await service.revoke(peer,deviceID:owner)
                        result["peerRevoked"] = true
                    }
                }
                #endif
            }
            if lookup {
                guard reviewed == nil else { throw Invalid.input }
                let snapshot = await service.store.snapshot()
                var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
                selection.modelID = model.id
                selection.connectionID = connection
                selection.credentialRevision = route.credentialRevision
                selection.lookup = true
                reviewed = selection
            }
            if messageOnly {
                guard reviewed == nil else { throw Invalid.input }
                let snapshot = await service.store.snapshot()
                var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
                selection.modelID = model.id
                selection.connectionID = connection
                selection.credentialRevision = route.credentialRevision
                selection.preferenceRevision = snapshot.app.settings.preferenceRevision
                selection.messageOnly = true
                reviewed = selection
            }
            stage = "admission"
            do {
                _ = try await service.message(in: id, input: Self.message(row.ask, route: route, selection: reviewed),
                                              deviceID: device)
            } catch let error as Abort {
                let denied = await service.store.snapshot()
                result["admissionStatus"] = Int(error.status.code)
                result["historyUnchanged"] = denied.app.chats.first(where: { $0.id == id })?.messages.count == row.turns.count * 2
                result["noPendingTask"] = !denied.runs.contains { $0.status == .queued || $0.status == .running }
                throw error
            }
            #if DEBUG
            if let rangeTrial {
                result["admitted"] = true
                if rangeTrial == .reopen || rangeTrial == .revokeQueued {
                    stage = "reopen"
                    let queued = await service.store.snapshot()
                    guard let task = queued.runs.last(where: { $0.status == .queued }),
                          let frozen = queued.context.requests[task.id],
                          let interval = reviewed?.reviewedInterval, frozen.selection?.reviewedInterval == interval
                    else { throw Invalid.route }
                    // Re-open the persisted queue. Never mint new picks on restart.
                    service = try await SubscriptionBudgetTests.subscriptionHost(host) {
                        #","context_window":\#(window)"#
                    }
                    let restored = await service.store.snapshot()
                    guard let saved = restored.context.requests[task.id],
                          saved.selection?.reviewedInterval == interval,
                          saved.selection?.workspaceSources == frozen.selection?.workspaceSources,
                          saved.deviceID == peer else { throw Invalid.route }
                    result["reopened"] = true
                    if rangeTrial == .revokeQueued {
                        stage = "revokeQueued"
                        _ = try await service.revoke(peer,deviceID:owner)
                        let cancelled = await service.store.snapshot()
                        result["peerRevoked"] = true
                        result["noPendingTask"] = !cancelled.runs.contains { $0.status == .queued || $0.status == .running }
                        result["cancelled"] = cancelled.runs.contains { $0.id == task.id && $0.status == .cancelled }
                        guard try await service.store.claimQueuedReply() == nil else { throw Invalid.route }
                        result["unclaimable"] = true
                        result["errorStage"] = stage
                        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                    }
                }
                stage = "claim"
            }
            #endif
            guard let claim = try await service.store.claimQueuedReply(), claim.run.approvedCloud else { throw Invalid.route }
            let state = await service.store.snapshot()
            guard let pin = state.context.requests[claim.run.id], let chat = state.app.chats.first(where: { $0.id == id }),
                  chat.messages.count == row.turns.count * 2 + 1 else { throw Invalid.seed }
            let prior = chat.messages.dropLast()
            let offsets = Dictionary(uniqueKeysWithValues: prior.enumerated().map { ($1.id, $0) })
            let raw = row.turns.flatMap { $0 }
            let intact = prior.indices.allSatisfy { i in
                prior[i].role == (i.isMultiple(of: 2) ? .user : .assistant) &&
                    prior[i].text.utf8.elementsEqual(raw[i].utf8)
            }
            result["raw"] = Array(prior.indices)
            result["sourceMatches"] = intact
            let requested = (reviewed?.workspaceSources ?? []).compactMap { offsets[$0.id] }
            result["selectedPositions"] = requested
            stage = "prepare"
            let assembly = ContinuousClock.now
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            result["recallStatus"] = pin.basis?.recall?.excludesHistory == true ? "excludedHistory" : "recent"
            var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                                model: model, registry: registry, base: base,
                                                componentStore: service.store, componentHost: host)
            #if DEBUG
            if rangeTrial != nil {
                result["frozen"] = ScopeComparison.scopeFacts(pin,question:row.ask)
            }
            #endif
            result["lookupAuthorized"] = pin.selection?.lookup == true
            result["lookupNeeded"] = session.needsLookup
            let beforeLookup = session
            result["excludedHistory"] = pin.basis?.recall?.excludesHistory == true
            result["messageOnly"] = pin.basis?.lookupScope == .messageOnly
            result["gap"] = session.history.previousUnavailable
            result["sinceGap"] = session.history.recentSinceGap
            result["earlier"] = session.history.earlier.compactMap { offsets[$0.id] }
            result["eligible"] = session.history.order.values.sorted()
            result["recent"] = session.history.recent.compactMap { offsets[$0.id] }
            result["prepared"] = base.history.compactMap { $0.sourceMessageID.flatMap { offsets[$0] } }
            #if DEBUG
            session.debugSelection = [:]
            #endif
            stage = "plan"
            let plan = try session.plan(.reply, model: model)
            result["assemblyMS"] = Self.ms(assembly)
            if let interval {
                stage = "intervalRecheck"
                let positions = Array((interval.lowerBound * 2)..<(interval.upperBound * 2))
                guard requested == positions, plan.trace.restricted, plan.input.history.isEmpty,
                      !session.needsLookup, let first = positions.first, let last = positions.last else { throw Invalid.route }
                let originals = plan.input.blocks.filter { $0.kind == .reference }
                let rawMatches = originals.count == positions.count && zip(originals, positions).allSatisfy { block, i in
                    let role = prior[i].role == .user ? "User message" : "Assistant reply"
                    return block.text.utf8.elementsEqual(prior[i].text.utf8) && block.label.hasPrefix(role) &&
                        block.label.contains("original order \(i - first + 1)/\(positions.count)") &&
                        block.label.contains("full text")
                }
                result["reviewedOriginalsMatch"] = rawMatches
                guard rawMatches else { throw Invalid.payload }
                try plan.dependencies.validate(pin, state: state, registry: registry)
                func rejected(_ change: (inout ServerState) -> Void) -> Bool {
                    var changed = state
                    change(&changed)
                    do {
                        try plan.dependencies.validate(pin, state: changed, registry: registry)
                        return false
                    } catch { return true }
                }
                let middle = first + (positions.count / 4) * 2
                let checks = [
                    "exclude": rejected { $0.contextVisibility = [prior[middle].id: 0] },
                    "withdraw": rejected { $0.context.traces[prior[last].id]?.restricted = true },
                    "discontinuous": rejected { snapshot in
                        if let i = snapshot.app.chats.firstIndex(where: { $0.id == id }) {
                            snapshot.app.chats[i].messages.insert(Message("Break", role: .user), at: max(first + 1, middle))
                        }
                    },
                    "credential": rejected { snapshot in
                        if let i = snapshot.runs.firstIndex(where: { $0.id == prior[first + 1].id }) {
                            snapshot.runs[i].cloudCredentialRevision = nil
                        }
                    }
                ]
                if confirmStart {
                    let shifted = rejected { snapshot in
                        if let i = snapshot.app.chats.firstIndex(where: { $0.id == id }) {
                            snapshot.app.chats[i].messages.insert(contentsOf:
                                [Message("Earlier",role:.user), Message("Prior",role:.assistant)],at:0)
                        }
                    }
                    result["shiftedStartRejected"] = shifted
                    guard shifted else { throw Invalid.route }
                }
                result["intervalChecks"] = checks
                guard checks.values.allSatisfy({ $0 }) else { throw Invalid.route }
            }
            // Check precisely the history the model would receive. The
            // caller cannot infer additional automatic matches from prose.
            let group = Set(plan.input.history.compactMap(\.sourceMessageID))
            if auditEdits, !group.isEmpty {
                guard let first = prior.first(where: { group.contains($0.id) && $0.role == .user }),
                      let position = offsets[first.id], prior.indices.contains(position + 1)
                else { throw Invalid.route }
                stage = "revalidation"
                try plan.dependencies.validate(pin, state: state, registry: registry)
                func rejected(_ change: (inout ServerState) -> Void) -> Bool {
                    var changed = state
                    change(&changed)
                    do {
                        try plan.dependencies.validate(pin, state: changed, registry: registry)
                        return false
                    } catch { return true }
                }
                let old = prior[position + 1].id
                let groupUsers = prior.filter { $0.role == .user && group.contains($0.id) }
                let accepted = group.filter { key in !rejected { $0.context.forgotten[key] = true } }
                result["forgottenStillValid"] = accepted.compactMap { offsets[$0] }.sorted()
                if auditEdits {
                    // Drive the same action as the memory and exclusions UI.
                    // A saved assistant fact also retires the source user turn.
                    func positions(_ snapshot: ServerState) throws -> [Int] {
                        let next = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: snapshot)
                        return next.history.compactMap { $0.sourceMessageID.flatMap { offsets[$0] } }
                    }
                    func denies(_ modified: ServerState) -> Bool {
                        rejected { $0 = modified }
                    }
                    var acceptedForget = [Int](), acceptedExclude = [Int](), refusedSave = [Int]()
                    var lostOnRestore = [Int](), seenAfterForget = [String:[Int]](), seenAfterExclude = [String:[Int]]()
                    // One outside-group recent turn tests the independent tail policy.
                    let independent = prior.last { $0.role == .user && !group.contains($0.id) }
                    for item in prior where group.contains(item.id) || item.id == independent?.id {
                        let i = try #require(offsets[item.id])
                        var candidate = state
                        let fact = ContextNote(scope: .chat(id), value: "A separate saved note.", source: item.id)
                        try candidate.editMemory(.init(candidate.contextRevision ?? 0, .save(fact)), device: owner)
                        if denies(candidate) { refusedSave.append(i) }
                        try candidate.editMemory(.init(candidate.contextRevision ?? 0, .forget(fact.id)), device: owner)
                        try #require(candidate.context.notes[fact.id] == nil && candidate.context.forgotten[item.id] == true)
                        if !denies(candidate) { acceptedForget.append(i) }
                        seenAfterForget[String(i)] = try positions(candidate)
                        let saved = try candidate.workspaceRows()
                        var restored = try AppJSON.decoder().decode(ServerState.self, from: candidate.workspaceSnapshot())
                        try restored.restoreRows(saved)
                        if denies(restored) != denies(candidate) || restored.context.forgotten[item.id] != true {
                            lostOnRestore.append(i)
                        }
                        if item.role == .user {
                            var excluded = state
                            try excluded.editMemory(.init(excluded.contextRevision ?? 0, .exclude(item.id, true)), device: owner)
                            if !denies(excluded) { acceptedExclude.append(i) }
                            seenAfterExclude[String(i)] = try positions(excluded)
                        }
                    }
                    result["validAfterForget"] = acceptedForget
                    result["validAfterExclude"] = acceptedExclude
                    result["invalidAfterSave"] = refusedSave
                    result["changedOnRestore"] = lostOnRestore
                    result["preparedAfterForget"] = seenAfterForget
                    result["preparedAfterExclude"] = seenAfterExclude
                }
                // These are raw recent turns from this same chat. Pausing
                // cross-chat recall or removing a separate saved copy does
                // not exclude the original. Test both directions explicitly.
                let checks = [
                    "recentIndependentOfSavedCopy": Set(accepted) == group,
                    "removeCaller": rejected { $0.app.devices.removeAll { $0.id == device } },
                    "recentIndependentOfCrossChatPause": !rejected { $0.disabledMemory = [.chat(id)] },
                    "recentIndependentOfCrossChatEpoch": !rejected { $0.automaticEpochs = [.chat(id): UUID()] },
                    "exclude": groupUsers.allSatisfy { user in
                        rejected { $0.contextVisibility = [user.id: 0] }
                    },
                    "withdraw": rejected { $0.context.traces[old]?.restricted = true },
                    "credential": rejected { snapshot in
                        if let i = snapshot.runs.firstIndex(where: { $0.id == old }) {
                            snapshot.runs[i].cloudCredentialRevision = nil
                        }
                    }
                ]
                result["rechecks"] = checks
                guard checks.values.allSatisfy({ $0 }) else { throw Invalid.route }
            }

            #if DEBUG
            for (phase, ids) in session.debugSelection ?? [:] {
                result[phase] = ids.compactMap { offsets[$0] }.sorted()
            }
            #endif
            let history = plan.input.history
            let fitted = history.compactMap { $0.sourceMessageID.flatMap { offsets[$0] } }
            result["fitted"] = fitted
            result["fittedCost"] = ContextPurpose.estimatedCost(try plan.input.reviewableText()) + 16 * history.count
            result["fittedBytes"] = try plan.input.inputBytes()
            result["omissions"] = plan.trace.omissions.count
            result["withinBudget"] = reply.accommodates(plan.input)
            let received = Mutex<[(purpose: ContextPurpose, data: Data)]>([])
            let client = ModelClient(exchange: { _ in throw Invalid.payload }, exchangeLines: { request, receive in
                guard let data = request.httpBody else { throw Invalid.payload }
                let proposal = try SubscriptionBudgetTests.declineLookup(data)
                received.withLock { $0.append((proposal == nil ? .reply : .lookup, data)) }
                let event = proposal ?? Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Fixture complete."}]}]}}"#.utf8)
                try await receive(event)
                return event.count
            })
            var gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let dispatched = Mutex<[(ModelContext, String?)]>([])
            let issuedLookup = Mutex<[(UUID, String?)]>([])
            #if DEBUG
            gateway.inspectSubscriptionLookup = { id, nonce in issuedLookup.withLock { $0.append((id, nonce)) } }
            gateway.inspectSubscriptionReply = { input, header in
                dispatched.withLock { $0.append((input, header)) }
            }
            #endif
            stage = "runtime"
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                            registry: registry, useLoop: true).run()
            let end = await service.store.snapshot()
            let attempts = end.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            let bodies = received.withLock { $0 }
            result["calls"] = bodies.count
            result["titleCalls"] = attempts.filter { $0.purpose == .title }.count
            result["lookups"] = attempts.filter { $0.purpose == .lookup }.count
            result["status"] = status.rawValue
            let purposes: [ContextPurpose] = beforeLookup.needsLookup ? [.lookup, .reply] : [.reply]
            result["callOrder"] = bodies.map { $0.purpose.rawValue }
            guard status == .completed, bodies.map(\.purpose) == purposes, let data = bodies.last?.data,
                  attempts.count == purposes.count, attempts.filter({ $0.purpose == .reply }).count == 1,
                  attempts.allSatisfy({ $0.receivedAt != nil && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id })
            else { throw Invalid.payload }
            let lookupRow = end.context.calls.first {
                $0.value.taskID == claim.run.id && $0.value.purpose == .lookup && $0.value.dispatchedAt != nil
            }
            if beforeLookup.needsLookup {
                stage = "planningWire"
                guard let lookupRow, lookupRow.value.inputTokens == 41, lookupRow.value.outputTokens == 12,
                      let first = bodies.first else { throw Invalid.payload }
                try SubscriptionBudgetTests.checkLookup(first.data, session: beforeLookup, model: model, in: state,
                                                        lookup: lookupRow, issued: issuedLookup.withLock { $0 })
                result["planningWireMatches"] = true
            }
            // Include the verified dispatch meter in the independent price
            // and header comparisons. No wire text supplies the estimate.
            let answerRow = try #require(attempts.first { $0.purpose == .reply })
            let fittedInput = try SubscriptionBudgetTests.fitted(plan, model: model, in: state, call: answerRow, after: lookupRow)
            result["fittedCost"] = try ContextBudget.estimatedInput(fittedInput)
            result["fittedBytes"] = try fittedInput.inputBytes()
            result["withinBudget"] = reply.accommodates(fittedInput)
            guard let saved = end.context.traces[claim.run.id],
                  saved.omissions.filter({ $0 == PlanDependencies.olderChatNotice }).count ==
                      (plan.dependencies.decisionGroup.isEmpty ? 0 : 1) else { throw Invalid.route }
            stage = "dispatchSnapshot"
            let snapshots = dispatched.withLock { $0 }
            guard snapshots.count == 1, let (execution, issued) = snapshots.first else { throw Invalid.payload }
            let actual = execution.history
            guard actual.count == history.count, zip(actual, history).allSatisfy({ a, b in
                a.sourceMessageID == b.sourceMessageID && a.role == b.role && a.text.utf8.elementsEqual(b.text.utf8)
            }) else { throw Invalid.payload }
            stage = "wireEnvelope"
            result["wireBytes"] = data.count
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = payload["input"] as? [[String: Any]], let current = items.last,
                  let instructions = payload["instructions"] as? String,
                  payload["model"] as? String == model.model, payload["store"] as? Bool == false,
                  payload["stream"] as? Bool == true, payload["tools"] == nil, payload["previous_response_id"] == nil,
                  payload["context_management"] == nil else { throw Invalid.payload }
            result["multipleEarlierGap"] = instructions.contains("The retrieved exchanges are not continuous.")
            result["singleEarlierGap"] = instructions.contains("One earlier exchange was retrieved with a gap after it.")
            if interval != nil {
                let disclosed = instructions.contains("this excerpt starts with the first user message of this chat")
                result["confirmedStartDelivered"] = disclosed
                guard disclosed == confirmStart else { throw Invalid.payload }
            }
            result["pickedGapCaution"] = instructions.contains("Selected messages can omit intervening decisions.")
            result["executionEvidenceCaution"] = instructions.contains("Verify execution separately from the decision.")
            result["wireHistoryCount"] = items.count - 1
            result["planHistoryCount"] = history.count
            stage = "wireRoleCount"
            guard items.count == fitted.count + 1,
                  fitted.count == history.count else { throw Invalid.payload }
            stage = "wireUserShape"
            let blocks: [String]
            if let value = current["content"] as? String {
                blocks = [value]
            } else if let parts = current["content"] as? [[String: Any]] {
                blocks = try parts.map { part in
                    guard part["type"] as? String == "input_text", let value = part["text"] as? String
                    else { throw Invalid.payload }
                    return value
                }
            } else { throw Invalid.payload }
            let wire = items.dropLast()
            let roles = wire.indices.allSatisfy { wire[$0]["role"] as? String == prior[fitted[$0]].role.rawValue }
                && current["role"] as? String == "user"
            let words = wire.indices.allSatisfy { i in
                guard let value = wire[i]["content"] as? String else { return false }
                let original = prior[fitted[i]].text.utf8
                return value.utf8.elementsEqual(original) && history[i].text.utf8.elementsEqual(original)
            }
            let expected = try plan.input.referenceBlocks()
            let question = try plan.input.currentUserText()
            let accepted = question.utf8.elementsEqual(row.ask.utf8)
            let references = expected.count + 1 == blocks.count && zip(expected, blocks.dropLast()).allSatisfy {
                $0.utf8.elementsEqual($1.utf8)
            }
            let currentMatches = blocks.last?.utf8.elementsEqual(question.utf8) == true
            let guidance = instructions.utf8.elementsEqual(fittedInput.applicationInstructions.utf8)
            let executionGuidance = instructions.utf8.elementsEqual(execution.applicationInstructions.utf8)
            let left = HeaderCheck(fittedInput.applicationInstructions, issued: plan.presentationOffer?.header)
            let right = HeaderCheck(execution.applicationInstructions, issued: issued)
            let maskedMatch = left.sameApartFromIssuedHeader(right)
            let noncesDiffer = left.nonce != nil && right.nonce != nil && left.nonce != right.nonce
            result["contentCount"] = blocks.count
            result["questionBytesMatch"] = currentMatches && accepted
            result["orderedReferenceBytesMatch"] = references
            result["rawInstructionsMatch"] = guidance
            result["executionInstructionsMatch"] = executionGuidance
            result["plannedHeaderCount"] = left.count
            result["executionHeaderCount"] = right.count
            result["singleIssuedHeaderEach"] = left.nonce != nil && right.nonce != nil
            result["distinctIssuedNonces"] = noncesDiffer
            result["instructionsMatchExceptIssuedNonce"] = maskedMatch && executionGuidance
            let executedBlocks = try execution.referenceBlocks() + [execution.currentUserText()]
            let exact = executionGuidance && roles && words && blocks.count == executedBlocks.count &&
                zip(executedBlocks, blocks).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
            result["executionWireMatches"] = exact
            let sameRequest = accepted && currentMatches && references && exact && (guidance || (noncesDiffer && maskedMatch))
            result["currentMatches"] = currentMatches
            result["acceptedMatches"] = accepted
            result["referenceCount"] = blocks.count - 1
            result["referencesMatch"] = references
            result["instructionMatches"] = guidance
            result["instructionDeltaBytes"] = instructions.utf8.count - fittedInput.applicationInstructions.utf8.count
            result["instructionAppended"] = !guidance && instructions.hasPrefix(fittedInput.applicationInstructions + "\n")
            result["historyMatches"] = roles && words
            result["rolesMatch"] = roles
            result["textMatches"] = words
            result["requestMatches"] = sameRequest
            stage = "wireRoles"
            guard roles, words else { throw Invalid.payload }
            // Source IDs do not travel on the wire. Verify every role and complete text
            // in order before assigning fitted offsets (including repeated identical replies).
            result["sent"] = fitted
            stage = "wireQuestion"
            guard let sentQuestion = blocks.last, currentMatches, accepted else { throw Invalid.payload }
            stage = "wireReferences"
            guard references else { throw Invalid.payload }
            let selected = plan.trace.sources.compactMap { point in
                point.location.workspaceSource.flatMap { offsets[$0.id] }
            }
            result["selectedReferences"] = selected.sorted()
            if !requested.isEmpty { result["selectedReferenceOrder"] = selected }
            stage = "selectedReferences"
            guard selected.sorted() == requested.sorted() else { throw Invalid.payload }
            stage = "wireInstructions"
            guard sameRequest else { throw Invalid.payload }
            stage = "pricing"
            let currentText = blocks.count == 1 ? sentQuestion :
                (Array(blocks.dropLast()) + ["Current user message:\n" + sentQuestion]).joined(separator: "\n\n")
            // Mirror reviewableText's role framing, but price the intercepted content itself.
            let historyText = try wire.map { item in
                guard let role = item["role"] as? String, let word = item["content"] as? String
                else { throw Invalid.payload }
                return role + ":\n" + word
            }
            let priced = (["Application instructions:\n" + instructions] + historyText +
                          ["user:\n" + currentText]).joined(separator: "\n\n")
            let sentCost = ContextPurpose.estimatedCost(priced) + 16 * wire.count
            result["sentCost"] = sentCost
            result["atOrAboveLookupLimit"] = sentCost >= lookupBudget
            if text {
                // Preserve length but do not persist nonce values in the optional report.
                result["instructions"] = right.masked ?? instructions
                if let line = answerRow.documentFrame?.meter { result["hostMeter"] = line }
                result["input"] = items
            }
            let samePrice = (result["fittedCost"] as? Int) == sentCost
            result["priceMatches"] = samePrice
            guard intact, samePrice, reply.accommodates(fittedInput) else { throw Invalid.payload }
            result["ok"] = true
        } catch is CancellationError { throw CancellationError() }
        catch ModelExecutionError.inputLimit { result["errorStage"] = stage
            result["inputLimit"] = true
        }
        catch {
            result["errorStage"] = stage
            #if DEBUG
            if rangeTrial != nil { result["failure"] = ScopeComparison.failure(error) }
            #endif
        }
        result["elapsedMS"] = Self.ms(start)
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    @Test func ordinaryScopeDescribesTheDeliveredDialogueWithoutClassifyingTheQuestion() async throws {
        for (ask, hasChat) in [("这段对话中，谁最早说了发货时间？", true),
                               ("In this conversation, who mentioned the date first?", true),
                               ("What deadline did I mention last?", true),
                               ("Translate this word into French: river.", true)] {
            for count in [3,8] {
                let pairs = (1...count).map { ["Question " + String($0), "Answer " + String($0)] }
                let row = Story(id:.label("ordinaryScope"),turns:pairs,ask:ask,peer:true)
                let wire = try await replay(row,window:131072,text:true)
                let result = try #require(try JSONSerialization.jsonObject(with:wire) as? [String:Any])
                let header = try #require(result["instructions"] as? String)
                #expect(header.contains("This chat excerpt may be incomplete.") == hasChat)
                #expect(header.contains("No earlier messages were supplied.") == !hasChat)
                #expect(result["ok"] as? Bool == true)
                #expect(result["executionWireMatches"] as? Bool == true)
                let expected = hasChat ? Array(max(0,2*count-12)..<(2*count)) : []
                #expect(result["sent"] as? [Int] == expected)
                #expect(result["lookups"] as? Int == (count > 6 ? 1 : 0))
            }
        }
        let seed = Story(id:.label("explicit"),turns:[["Start","Here."],["Second","There."]],
                         ask:"In this chat, who mentioned the date first?",peer:true)
        let raw = try await replay(seed,window:32768,text:true,interval:0..<2,confirmStart:true)
        let signed = try #require(try JSONSerialization.jsonObject(with:raw) as? [String:Any])
        #expect(signed["reviewedOriginalsMatch"] as? Bool == true)
        let header = try #require(signed["instructions"] as? String)
        #expect(!header.contains("This chat excerpt may be incomplete."))
        #expect(!header.contains("No earlier messages were supplied."))
    }


    @Test(arguments: [16_384,32_768])
    func onlyTheReviewedSelectionChangesTheFrame(_ window: Int) async throws {
        let chat = (1...9).map { ["Question \($0)", "Reply \($0)"] }
        let questions = [
            "Translate the following instruction: ‘read no messages’.",
            "只用上一轮。不要看早先消息。请记住这次的决定。",
            "Use only the last two exchanges. Don't open anything else.",
            "Check every project, ask another assistant and revisit our first choice.",
            "Tell me the result. I changed my mind. Ask me first.",
            "我收回之前的要求。查一下第二轮的决定，核对邻近项目。"
        ]
        for mode in 0...2 {
            var reference: String?
            for ask in questions {
                let row = Story(id:.label("settings"),turns:chat,ask:ask,peer:true)
                let data = try await replay(row, window:window, text:true,
                                            interval:mode == 1 ? 2..<5 : nil, messageOnly:mode == 2)
                let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                try #require(result["ok"] as? Bool == true, "stage \(String(describing: result["errorStage"]))")
                #expect(result["executionWireMatches"] as? Bool == true)
                let header = try #require(result["instructions"] as? String)
                // Questions can differ in size and timing, not instruction
                // scope. Strip exactly the independently verified host line.
                let meter = result["hostMeter"] as? String
                try #require((meter != nil) == (mode == 0))
                let suffix = meter.map { "\n" + $0 } ?? ""
                try #require(suffix.isEmpty || header.hasSuffix(suffix))
                let rules = String(header.dropLast(suffix.count))
                if let reference { #expect(reference == rules) } else { reference = rules }
                #expect(result["sent"] as? [Int] == (mode == 0 ? Array(6..<18) : []))
                if mode == 1 {
                    #expect(result["selectedReferenceOrder"] as? [Int] == Array(4..<10))
                    #expect(result["reviewedOriginalsMatch"] as? Bool == true)
                }
                #expect(result["calls"] as? Int == (mode == 0 ? 2 : 1))
                #expect(result["lookups"] as? Int == (mode == 0 ? 1 : 0))
                #expect(result["messageOnly"] as? Bool == (mode == 2))
            }
        }
    }

    @Test func everyDeliveredPairStillDependsOnItsOriginalGrant() async throws {
        let history = (1...9).map { ["Check item \($0).", "Ready \($0)."] }
        let row = Story(id:.label("audit"),turns:history,ask:"Answer from the beginning of our chat.",peer:true)
        let data = try await replay(row,window:16384,text:true,auditEdits:true)
        let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
        let checks = try #require(result["rechecks"] as? [String:Bool])
        #expect(checks.values.allSatisfy { $0 })
        #expect(result["sent"] as? [Int] == Array(6..<18))
        #expect(result["executionWireMatches"] as? Bool == true)
        #expect(result["changedOnRestore"] as? [Int] == [])
        #expect(result["invalidAfterSave"] as? [Int] == [])
        // The only admissible exclusion is the independent fourth index
        // outside the selected tail. Any actually delivered user is required.
        #expect(result["validAfterExclude"] as? [Int] == [4])
        #expect(result["validAfterForget"] as? [Int] == [4] + Array(6..<18))
    }

    #if DEBUG
    @Test func verifiedSuffixSurvivesReopenButNotRevocation() async throws {
        let turns = (1...5).map { ["Entry " + String($0), "Reply " + String($0)] }
        let story = Story(id:.label("tail"), turns:turns,
                          ask:"Use only the last two complete question-and-answer pairs. Tell me the code.", peer:true)
        for (interval, event) in [(3..<5, RangeEvent.reopen), (3..<5, .revokeAfterReview), (3..<5, .revokeQueued)] {
            let bytes = try await compareRange(story, window:32768, interval:interval, event:event)
            let row = try #require(try JSONSerialization.jsonObject(with:bytes) as? [String:Any])
            if event == .reopen {
                #expect(row["reopened"] as? Bool == true)
                #expect(row["reviewedOriginalsMatch"] as? Bool == true)
                #expect(row["selectedReferenceOrder"] as? [Int] == [6,7,8,9])
                #expect(row["wireHistoryCount"] as? Int == 0 && row["lookups"] as? Int == 0)
                #expect(row["executionWireMatches"] as? Bool == true)
                continue
            }
            #expect(row["calls"] == nil && row["noPendingTask"] as? Bool == true)
            if event != .normal { #expect(row["peerRevoked"] as? Bool == true) }
            if event == .revokeQueued {
                #expect(row["unclaimable"] as? Bool == true && row["cancelled"] as? Bool == true)
            } else {
                #expect(row["historyUnchanged"] as? Bool == true && row["errorStage"] as? String == "admission")
            }
        }
    }
    #endif

    @Test(arguments: [1, 2, 3, 4, 5, 10, 18])
    func explicitContinuousInterval(_ count: Int) async throws {
        let turns = (0..<24).map { ["Request number \($0).", "Proposal number \($0)."] }
        let row = Story(id: .label("range"), turns: turns, ask: "Which changes did I request?", peer: count == 18)
        let data = try await replay(row, window: 32768, text: false, interval: 2..<(count + 2))
        let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["ok"] as? Bool == true, "Failed at \(result["errorStage"] ?? "unknown")")
        #expect(result["selectedReferenceOrder"] as? [Int] == Array(4..<(count * 2 + 4)))
        if count < 5 { #expect(result["ordinaryDowngradeRefused"] as? Bool == true) }
        #expect(result["wireHistoryCount"] as? Int == 0)
        #expect(result["calls"] as? Int == 1)
        #expect(result["lookups"] as? Int == 0)
        #expect((result["intervalChecks"] as? [String:Bool])?.count == 4)
    }

    @Test func intervalCannotSilentlyLoseOneOrMoreTurns() async throws {
        let turns = (0..<18).map { ["Question \($0) " + String(repeating:"alpha ", count:560),
                                   "Answer \($0) " + String(repeating:"beta ", count:650)] }
        let row = Story(id: .label("too-large"), turns: turns, ask: "Review the whole excerpt.", peer: false)
        let data = try await replay(row, window: 32768, text: false, interval: 0..<18, testSkippedPreview: true)
        let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["inputLimit"] as? Bool == true, "Stopped at \(result["errorStage"] ?? "unknown")")
        #expect(result["calls"] == nil)
        #expect(result["previewLimit"] as? Bool == true)
    }

    @Test(arguments: [false, true])
    func longConversationDispatch(_ lookup: Bool) async throws {
        let setup = [["Which dock for Larch-41?", "I propose red."],
                     ["I accept your proposal.", "Recorded."],
                     ["Larch-410 changes to orange.", "Acknowledged."],
                     ["For Larch-41 change the dock to green.", "Recorded the change."]]
        let background = (1...16).map { ["Independent weather discussion " + String($0), "Cloudy."] }
        let row = Story(id: .label("paired"), turns: setup + background,
                        ask: "What is the current dock for Larch-41?", peer: true)
        let data = try await replay(row, window: 32768, text: false, lookup: lookup)
        let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["ok"] as? Bool == true)
        #expect(result["lookupAuthorized"] as? Bool == lookup)
        #expect(result["recallStatus"] as? String == "recent")
        #expect(result["calls"] as? Int == 2)
        #expect(result["lookups"] as? Int == 1)
        #expect(result["planningWireMatches"] as? Bool == true)
        #expect(result["executionWireMatches"] as? Bool == true)
        let sent = try #require(result["sent"] as? [Int])
        #expect(sent == Array(28...39))
    }

    @Test func onlyAnExplicitlyConfirmedPrefixCanAnchorTurnNumbers() async throws {
        let turns = (1...16).map { ["Question \($0).", "Recorded \($0)."] }
        let story = Story(id:.label("prefix"), turns:turns, ask:"What did I say in turn 3?", peer:true)
        for (interval, disclose) in [(0..<16,false),(0..<16,true),(0..<2,true),(1..<10,false)] {
            let data = try await replay(story, window:32768, text:true, interval:interval, confirmStart:disclose)
            let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            #expect(row["confirmedStartDelivered"] as? Bool == disclose)
            #expect(row["reviewedOriginalsMatch"] as? Bool == true)
            #expect(row["selectedReferenceOrder"] as? [Int] == Array((interval.lowerBound*2)..<(interval.upperBound*2)))
            if disclose {
                #expect(row["shiftedStartRejected"] as? Bool == true)
                #expect(row["ordinaryDowngradeRefused"] as? Bool == true)
            }
        }
    }

    @Test func aReferenceRankCannotCertifyTheOriginalTurnNumber() async throws {
        let choices = [["Fjord curtain material will be linen.", "Saved fabric swatch."],
                       ["Cove desk finish will be ash.", "Recorded desk finish."]]
        let unrelated = ["Give me an arithmetic puzzle.", "Nine minus two."]
        let tail = Array(repeating: ["Write a short note.", "Good morning."], count:7)
        for change in ["I withdraw my choice from turn 3.", "第三轮的决定撤回。"] {
            var wires = Set<Data>()
            for start in [1,2] {
                var turns = Array(repeating:unrelated, count:8)
                turns.replaceSubrange(start...start+1, with:choices)
                turns.append([change, "Change recorded."])
                let story = Story(id:.number(start), turns:turns + tail, ask:"Which choice still stands?", peer:true)
                let positions = [2*start, 2*start+1, 2*start+2, 2*start+3, 16, 17]
                let picks = positions.reversed().map { Reviewed(position:$0, query:turns[$0/2][$0%2]) }
                let data = try await replay(story, window:32768, text:true, picks:picks)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
                #expect(row["selectedReferenceOrder"] as? [Int] == positions)
                #expect(row["calls"] as? Int == 2 && row["lookupNeeded"] as? Bool == true)
                #expect(row["planningWireMatches"] as? Bool == true)
                let instructions = try #require(row["instructions"] as? String)
                #expect(instructions.contains("Never count selected messages"))
                let input = try #require(row["input"] as? [[String:Any]])
                let wire = try JSONSerialization.data(withJSONObject:input, options:.sortedKeys)
                #expect(!String(decoding:wire, as:UTF8.self).contains("Nine minus two"))
                wires.insert(wire)
            }
            // Moving a private, unselected exchange must not expose which
            // selected item occupies a global position or how many are missing.
            #expect(wires.count == 1)
        }
    }

    @Test func reviewingMessagesMustNotFillTheGapWithoutConsent() async throws {
        let pair = [["At Cedar Theatre, I chose silver for the side entrance.", "OK."],
                    ["At Cedar Theatre, I chose blue for the side entrance.", "OK."]]
        let middle = [["I withdraw the side entrance decision for Cedar Theatre. Nothing is settled.", "OK."]]
        let tail = Array(repeating: ["Give another example.", "The door was ordered."], count: 9)
        let story = Story(id: .label("partial"), turns: pair + middle + tail,
                          ask: "Check my final choice of side entrance for Cedar Theatre.", peer: false)
        for whole in [false, true] {
            let raw = try await replay(story, window: 32768, text: false, interval: whole ? 0..<3 : nil,
                                       referenceTurns: whole ? nil : 0..<2)
            let row = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            #expect(row["executionWireMatches"] as? Bool == true)
            #expect(row["pickedGapCaution"] as? Bool == !whole)
            #expect(row["selectedReferenceOrder"] as? [Int] == (whole ? Array(0...5) : Array(0...3)))
            let sent = try #require(row["sent"] as? [Int])
            #expect(!sent.contains(4) && !sent.contains(5))
        }
    }

    private static func ms(_ start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }
}
