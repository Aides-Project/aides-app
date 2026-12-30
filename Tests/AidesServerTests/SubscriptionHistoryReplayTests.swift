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
        let variants = [32768, 65536, 131072]
        let windows = try env["AIDES_SUBSCRIPTION_HISTORY_WINDOWS"]?.components(separatedBy: ",").map {
            guard let n = Int($0), variants.contains(n) else { throw Invalid.window }
            return n
        } ?? variants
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
                        refusedDraft: String? = nil, auditEdits: Bool = false, referenceTurns: Range<Int>? = nil,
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
            if let refusedDraft {
                let before = await service.store.snapshot()
                do {
                    _ = try await service.message(in:id,input:Self.message(refusedDraft,route:route),deviceID:device)
                    throw Invalid.route
                } catch let failure as Abort where failure.reason == TurnOmission.cloudRangeNotice {
                    let after = await service.store.snapshot()
                    guard before.runs.map(\.id) == after.runs.map(\.id),
                          Set(before.context.calls.keys) == Set(after.context.calls.keys),
                          before.app.chats.first(where: { $0.id == id })?.messages.map(\.id) ==
                              after.app.chats.first(where: { $0.id == id })?.messages.map(\.id) else { throw Invalid.route }
                    result["draftDeclined"] = true
                }
            }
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
                let review = error.status.code == 400 &&
                    [TurnOmission.cloudRangeNotice, TurnOmission.boundedRangeNotice,
                     TurnOmission.localProcessingNotice, TurnOmission.audienceNotice].contains(error.reason)
                guard review || rangeTrial != nil else { throw error }
                if review {
                    result["requiresRangeReview"] = true
                    if error.reason == TurnOmission.boundedRangeNotice { result["limitedHistoryUnverified"] = true }
                    result["reviewReason"] = error.reason == TurnOmission.audienceNotice ? "recipient" :
                        error.reason == TurnOmission.localProcessingNotice ? "device" : "history"
                    if error.reason == TurnOmission.localProcessingNotice { result["requiresLocalModel"] = true }
                }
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
            #if DEBUG
            let events = Mutex<[(SubscriptionRecall.Stage, Int?)]>([])
            let base = try SubscriptionRecall.$observe.withValue({ phase, position in
                events.withLock { $0.append((phase, position)) }
            }) {
                try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            }
            let stages = events.withLock { $0 }
            var indices = [String: [Int]]()
            for (phase, position) in stages {
                if let position { indices[phase.rawValue, default: []].append(position) }
            }
            let outcome: String
            if let last = stages.last { outcome = last.0.rawValue }
            else if pin.basis?.recall?.excludesHistory == true { outcome = "excludedHistory" }
            else if TurnOmission(row.ask) != nil { outcome = "turnOmission" }
            else { outcome = "outsidePreparation" }
            result["recallStatus"] = outcome
            result["recallStages"] = Set(stages.map { $0.0.rawValue }).sorted()
            result["recallPositions"] = indices.mapValues { $0.sorted() }
            #else
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            #endif
            var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                                model: model, registry: registry, base: base)
            #if DEBUG
            if rangeTrial != nil {
                result["frozen"] = ScopeComparison.scopeFacts(pin,question:row.ask)
            }
            #endif
            result["lookupAuthorized"] = pin.selection?.lookup == true
            result["lookupNeeded"] = session.needsLookup
            result["excludedHistory"] = pin.basis?.recall?.excludesHistory == true
            result["messageOnly"] = pin.basis?.lookupScope == .messageOnly
            result["unresolvedOmission"] = session.history.unresolvedOmission
            result["omittedUserPositions"] = session.history.omittedTurns.compactMap { offsets[$0] }.sorted()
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
            if lookup, !session.history.recalledGroup.isEmpty {
                let group = session.history.recalledGroup
                result["earlierGroup"] = group.compactMap { offsets[$0] }.sorted()
                guard plan.trace.restricted, let first = prior.first(where: { group.contains($0.id) && $0.role == .user }),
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
                let checks = [
                    "forget": accepted.isEmpty,
                    "removeCaller": rejected { $0.app.devices.removeAll { $0.id == device } },
                    "pause": rejected { $0.disabledMemory = [.chat(id)] },
                    "newEpoch": rejected { $0.automaticEpochs = [.chat(id): UUID()] },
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
                #if DEBUG
                if let positions = indices["interveningQuestion"] {
                    let blocked = positions.allSatisfy { p in
                        prior.indices.contains(p + 1) &&
                            rejected { $0.context.forgotten[prior[p].id] = true } &&
                            rejected { $0.context.traces[prior[p+1].id]?.restricted = true }
                    }
                    result["bridgeRechecked"] = blocked
                    guard blocked else { throw Invalid.route }
                }
                #endif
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
            let received = Mutex<[Data]>([])
            let client = ModelClient(exchange: { _ in throw Invalid.payload }, exchangeLines: { request, receive in
                guard let data = request.httpBody else { throw Invalid.payload }
                received.withLock { $0.append(data) }
                let event = Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Fixture complete."}]}]}}"#.utf8)
                try await receive(event)
                return event.count
            })
            var gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let dispatched = Mutex<[(ModelContext, String?)]>([])
            #if DEBUG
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
            guard status == .completed, bodies.count == 1, let data = bodies.first,
                  attempts.count == 1, attempts.first?.purpose == .reply, attempts.first?.receivedAt != nil
            else { throw Invalid.payload }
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
            let guidance = instructions.utf8.elementsEqual(plan.input.applicationInstructions.utf8)
            let executionGuidance = instructions.utf8.elementsEqual(execution.applicationInstructions.utf8)
            let left = HeaderCheck(plan.input.applicationInstructions, issued: plan.presentationOffer?.header)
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
            result["instructionDeltaBytes"] = instructions.utf8.count - plan.input.applicationInstructions.utf8.count
            result["instructionAppended"] = !guidance && instructions.hasPrefix(plan.input.applicationInstructions + "\n")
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
                result["input"] = items
            }
            let samePrice = (result["fittedCost"] as? Int) == sentCost
            result["priceMatches"] = samePrice
            guard intact, samePrice, reply.accommodates(plan.input) else { throw Invalid.payload }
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
                               ("Translate this word into French: river.", false)] {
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
                #expect(result["lookups"] as? Int == 0)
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

    @Test func withdrawnChatPermissionCannotBeRevivedByEarlierApproval() async throws {
        let pairs = (1...7).map { ["Sample " + String($0), "Reply " + String($0)] }
        let zh = "这轮不要查项目记忆，可以读我们之前的对话。"
        let en = "Do not check project memory. You may read our previous conversation. "
        for ask in [zh + "原来准看的聊天这回全都不要读。我选了哪种颜色？",
                    zh + "我撤回刚才的许可。代号是什么？",
                    en + "I withdraw that permission. What was the name?",
                    en + "Do not consult the chat I originally approved. Which name was it?"] {
            let row = Story(id:.label("withdrawn"), turns:pairs, ask:ask, peer:true)
            let rules = RecallDirections(ask)
            #expect(rules.excludeSaved && rules.excludeChat)
            for mode in 0...5 {
                let range = mode == 2 || mode == 4 ? 0..<2 : 5..<7
                let raw = try await replay(row,window:32768,text:false,lookup:mode==1,
                                           interval:mode==2 || mode==3 ? range : nil,
                                           referenceTurns:mode>=4 ? range : nil)
                let result = try #require(try JSONSerialization.jsonObject(with:raw) as? [String:Any])
                if mode < 2 && result["ok"] as? Bool == true {
                    #expect(result["executionWireMatches"] as? Bool == true)
                    #expect(result["wireHistoryCount"] as? Int == 0 && result["lookups"] as? Int == 0)
                } else {
                    #expect(result["errorStage"] as? String == "admission")
                    #expect(result["calls"] == nil)
                }
            }
        }
        for ask in [zh + "这次别保存聊天记录。代号是什么？",
                    en + "Don't save the chat. What was the name?",
                    en + "I withdraw my permission to store the chat. What was the name?",
                    zh + "请翻译「原来准看的聊天这回全都不要读」。",
                    en + "Do not mention the chat in the answer. What was the name?"] {
            let rules = RecallDirections(ask)
            #expect(!rules.excludeChat && rules.excludeSaved && rules.consultHistory)
        }
    }

    @Test func reviewedMessagesDoNotApproveProjectMemory() async throws {
        let pairs = (1...5).map { ["Sample " + String($0), "Reply " + String($0)] }
        for (index, ask) in ["Do not check project memory this time. You can read our previous conversation. Which name did we use?",
                             "这轮不要查项目记忆，可以读我们之前的对话。上次用了哪个名字？"].enumerated() {
            let row = Story(id:.label("reviewChat"), turns:pairs, ask:ask, peer:true)
            for interval in [true,false] {
                let result = try await replay(row,window:32768,text:false,interval:interval ? 0..<2 : nil,
                                              referenceTurns:interval ? nil : 0..<2, confirmStart:interval)
                let meta = try #require(try JSONSerialization.jsonObject(with:result) as? [String:Any])
                let stage = meta["errorStage"] as? String ?? "complete"
                print("checked-chat case=\(index) interval=\(interval) stage=\(stage)")
                #expect(meta["ok"] as? Bool == true)
                #expect(meta["selectedReferenceOrder"] as? [Int] == Array(0..<4))
                #expect(meta["lookups"] as? Int == 0)
                #expect(meta["executionWireMatches"] as? Bool == true)
                if interval { #expect(meta["wireHistoryCount"] as? Int == 0) }
            }
        }
    }

    @Test func boundsSurviveBothGeneralConsentAndSignedSelection() async throws {
        let pairs = (1...7).map { ["Question " + String($0), "Answer " + String($0)] }
        let accepted = [
            "咱们选了什么图案来着？就从刚才最后两对问答里找。",
            "Go by my last 2 questions and your replies to them, nothing else. Which colour did I choose?",
            "这轮不要查项目记忆，可以读我们之前的对话。只能使用最近两轮问答。代号是什么？",
            "Do not check project memory this time. You can read our previous conversation. Use only our last two exchanges. Which colour did I choose?"
        ]
        let unresolved = ["Use the last two questions without any replies. Which city?",
                          "只用最近两轮问答里关于住宿的部分。选了哪家？"]
        for question in accepted + unresolved {
            let row = Story(id:.label("pairedBounds"), turns:pairs, ask:question, peer:true)
            for interval: Range<Int>? in [nil, 0..<2, 5..<7] {
                let data = try await replay(row,window:32768,text:false,interval:interval)
                let result = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
                if interval == 5..<7 && accepted.contains(question) {
                    #expect(result["ok"] as? Bool == true)
                    #expect(result["selectedReferenceOrder"] as? [Int] == Array(10..<14))
                    #expect(result["reviewedOriginalsMatch"] as? Bool == true)
                    #expect(result["wireHistoryCount"] as? Int == 0 && result["lookups"] as? Int == 0)
                    #expect(result["executionWireMatches"] as? Bool == true)
                } else {
                    #expect(result["errorStage"] as? String == "admission")
                    #expect(result["calls"] == nil)
                }
            }
        }
    }

    @Test func countedDialogueRequiresTheExactReviewedPairs() async throws {
        let pairs = (1...7).map { ["Sample " + String($0), "Reply " + String($0)] }
        for (ask, count) in [
            ("Do not check project memory. You may read our previous conversation. Go back no more than two question-and-answer pairs. What was the name?", 2),
            ("这轮不要查项目记忆，可以读我们之前的对话。最多往回看两轮。我选了哪种颜色？", 2),
            ("只让模型看最近两轮。代号是什么？", 2),
            ("往回看两轮就好，一问一答算一轮，更早的都别用。咱们定的系带是什么颜色？", 2),
            ("The latest question and answer only, please. What's the code name?", 1),
            ("Can you tell me what the invitation pattern was? Base your answer solely on the two most recent pairs of questions and answers.", 2),
            ("这轮不要查项目记忆，可以读我们之前的对话。我只准参考最近两轮完整的问答。代号是什么？", 2),
            ("Do not check project memory. You may read our previous conversation. Stick to the final two rounds of Q&A. Which city?", 2),
            ("只看最近三轮完整问答，邀请函的系带是什么颜色？", 3),
            ("请把参考范围限定在我最近 2 次提问和你对应的回答里。邀请函配的是什么颜色的系带？", 2),
            ("Using only the last three complete question-and-answer pairs, what color is the invitation ribbon?", 3),
            ("Remind me which pattern we're using. Stick to the final two rounds of Q&A in this chat.", 2)
        ] {
            let row = Story(id:.label("wholePairs"), turns:pairs, ask:ask, peer:true)
            let rules = RecallDirections(ask)
            #expect(rules.requiresRange)
            #expect(rules.exactTail == count)
            let start = 7-count
            for mode in 0...4 {
                let selected: Range<Int>? = mode == 2 ? (start-1)..<7 : mode == 4 ? start..<7 : nil
                let quote: Range<Int>? = mode == 3 ? start..<7 : nil
                let raw = try await replay(row,window:32768,text:false,lookup:mode == 1,
                                           interval:selected,referenceTurns:quote)
                let result = try #require(try JSONSerialization.jsonObject(with:raw) as? [String:Any])
                let sent = result["ok"] as? Bool == true
                let stage = result["errorStage"] as? String ?? "complete"
                print("counted-pairs count=\(count) mode=\(mode) stage=\(stage)")
                if mode == 4 {
                    #expect(sent)
                    #expect(result["selectedReferenceOrder"] as? [Int] == Array(2*start..<14))
                    #expect(result["reviewedOriginalsMatch"] as? Bool == true)
                    #expect(result["wireHistoryCount"] as? Int == 0 && result["lookups"] as? Int == 0)
                    #expect(result["executionWireMatches"] as? Bool == true)
                } else {
                    #expect(!sent && stage == "admission")
                    #expect(result["calls"] == nil)
                    if mode < 2 {
                        #expect(result["noPendingTask"] as? Bool == true && result["historyUnchanged"] as? Bool == true)
                    }
                }
            }
        }
    }

    @Test func boundedSharingBlocksUnreviewedSources() async throws {
        let pairs = (1...7).map { ["Sample " + String($0), "Reply " + String($0)] }
        let row = Story(id:.label("bounded"), turns:pairs, ask:"Please share just the last 3 turns with the model. Leave stored project facts out. What ribbon colour did I choose?", peer:true)
        for lookup in [false,true] {
            let data = try await replay(row,window:32768,text:false,lookup:lookup)
            let result = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(result["errorStage"] as? String == "admission")
            #expect(result["requiresRangeReview"] as? Bool == true)
            #expect(result["historyUnchanged"] as? Bool == true)
            #expect(result["noPendingTask"] as? Bool == true)
            #expect(result["calls"] == nil)
        }
        // An additive quote can never prove that recent messages are absent.
        let data = try await replay(row,window:32768,text:false,referenceTurns:4..<7)
        let rejected = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
        #expect(rejected["errorStage"] as? String == "admission")
        #expect(rejected["calls"] == nil)
    }

    @Test func exactReviewedSuffixCanSatisfyACountWithoutMemory() async throws {
        let clauses = [
            "Please share just the last 3 turns with the model. Leave stored project facts out. What ribbon colour did I choose?",
            "Give the model only our last three exchanges. Don't pass along any project memories. Which colour did I choose?",
            "Which colour did I choose? Limit the model to the three exchanges immediately before this question. Leave out anything earlier and all project memories.",
            "只把最近三轮问答交给模型。不要读项目记忆。我选了哪种颜色？"
        ]
        for (index, ask) in clauses.enumerated() {
            let directions = RecallDirections(ask)
            #expect(directions.exactTail == 3)
            for count in [3, 7] {
                let row = Story(id:.label("signedTail"), turns:(1...count).map { ["Sample " + String($0), "Recorded."] },
                                ask:ask, peer:true)
                let result = try await replay(row, window:32768, text:false, interval:(count-3)..<count,
                                              confirmStart:count == 3)
                let meta = try #require(try JSONSerialization.jsonObject(with: result) as? [String:Any])
                let stage = meta["errorStage"] as? String ?? "complete"
                print("checked-tail case=\(index) size=\(count) stage=\(stage) review=\(meta["requiresRangeReview"] as? Bool == true)")
                try #require(meta["ok"] as? Bool == true)
                #expect(meta["reviewedOriginalsMatch"] as? Bool == true)
                #expect(meta["selectedReferenceOrder"] as? [Int] == Array(2*(count-3)..<(2*count)))
                #expect(meta["wireHistoryCount"] as? Int == 0 && meta["lookups"] as? Int == 0)
                #expect(meta["executionWireMatches"] as? Bool == true)
            }
        }
    }

    #if DEBUG
    @Test func verifiedSuffixSurvivesReopenButNotRevocation() async throws {
        let turns = (1...5).map { ["Entry " + String($0), "Reply " + String($0)] }
        let story = Story(id:.label("tail"), turns:turns,
                          ask:"Use only the last two complete question-and-answer pairs. Tell me the code.", peer:true)
        for (interval, event) in [(Range<Int>?.none, RangeEvent.normal), (1..<3, .normal), (2..<5, .normal),
                                  (3..<5, .reopen), (3..<5, .revokeAfterReview), (3..<5, .revokeQueued)] {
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

    @Test func reviewedTailRejectsConflictsAndUnverifiedPositions() async throws {
        let ask = "Give the model only our last three exchanges. Don't pass along any project memories. Which colour did I choose?"
        let pairs = (1...6).map { ["Sample " + String($0), "Recorded."] }
        for (range, veto) in [(0..<3, ""), (4..<6, ""), (2..<6, ""), (3..<6, " Ignore the last turn."),
                               (3..<6, " Don't use chat history."), (3..<6, " Use only this message."),
                               (3..<6, " Use only our last two exchanges."), (3..<6, " Do not send this to the cloud.")] {
            let row = Story(id:.label("conflictingTail"), turns:pairs, ask:ask + veto, peer:true)
            let data = try await replay(row,window:32768,text:false,interval:range)
            let result = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(result["ok"] as? Bool == false)
            #expect(result["errorStage"] as? String == "admission")
            #expect(result["calls"] == nil)
        }
    }

    @Test func aSharedReadVerbVetoesBothOperands() async throws {
        for ban in ["Use neither chat history nor project memory.",
                    "这回咱们把聊天记录和项目里保存的记忆都先搁一边，哪样都别拿来用。",
                    "Please consult neither the saved project facts nor our previous conversation.",
                    "Draw on neither our chat history nor the project memories."] {
            let ask = ban + " What time did we agree?"
            let rules = RecallDirections(ask)
            let limits = RecallSources(rules, recall:RecallPolicy(ask), isolated:false)
            #expect(!limits.chat && !limits.facts && !limits.suggestions)
            for count in [3,5] {
                let row = Story(id:.label("pairedVeto"),turns:(1...count).map { ["Time \($0)", "Understood."] },ask:ask,peer:true)
                let automatic = try await replay(row,window:131072,text:false)
                let received = try #require(try JSONSerialization.jsonObject(with:automatic) as? [String:Any])
                #expect(received["ok"] as? Bool == true)
                #expect(received["wireHistoryCount"] as? Int == 0)
                #expect(received["executionWireMatches"] as? Bool == true)
                for range in [0..<2, 0..<3] {
                    for selected in [true,false] {
                        let data = try await replay(row,window:131072,text:false,interval:selected ? range : nil,
                                                    referenceTurns:selected ? nil : range,confirmStart:selected)
                        let denied = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
                        #expect(denied["errorStage"] as? String == "admission")
                        #expect(denied["calls"] == nil)
                    }
                }
            }
        }
        for allowed in ["Translate ‘Use neither chat history nor project memory.’",
                        "Save neither chat history nor project memory.",
                        "Mention neither chat history nor project memory in your answer.",
                        "Use both our chat history and project memory."] {
            let rules = RecallDirections(allowed)
            #expect(!rules.excludeChat && !rules.excludeSaved)
        }
    }

    @Test func aCountDoesNotVerifyAnInputRange() async throws {
        let question = "Limit the model to the three exchanges immediately before this question. Leave out anything earlier and all project memories. Which colour did I choose?"
        for count in [3, 7] {
            let pairs = (1...count).map { ["Sample " + String($0), "Recorded."] }
            let row = Story(id:.label("recent"), turns:pairs, ask:question, peer:true)
            let data = try await replay(row, window:32768, text:false)
            let result = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(result["requiresRangeReview"] as? Bool == true)
            #expect(result["limitedHistoryUnverified"] as? Bool == true)
            #expect(result["historyUnchanged"] as? Bool == true)
            #expect(result["noPendingTask"] as? Bool == true)
            let current = try await replay(row, window:32768, text:false, messageOnly:true)
            let only = try #require(try JSONSerialization.jsonObject(with:current) as? [String:Any])
            #expect(only["ok"] as? Bool == true)
            #expect(only["sent"] as? [Int] == [])
            #expect(only["executionWireMatches"] as? Bool == true)
        }
    }

    @Test func transferAndOutputLimitsHaveDifferentRecipients() async throws {
        let pairs = (1...6).map { ["We met in garden " + String($0), "Recorded."] }
        for ask in ["不要把关于夏天那段传给模型。我们在哪里见面？",
                    "Please do not forward the discussion about flowers to the cloud. When was it?",
                    "Keep our conversation about flowers on this computer. When was it?",
                    "Do not send turn 2 to the model. Do not upload that section to the cloud."] {
            for selection: Range<Int>? in [nil, 0..<6] {
                let row = Story(id:.label("private"), turns:pairs, ask:ask, peer:selection != nil)
                let data = try await replay(row, window:32768, text:false, interval:selection)
                let r = try #require(try JSONSerialization.jsonObject(with: data) as? [String:Any])
                #expect(r["requiresRangeReview"] as? Bool == true, "case=\(ask.utf8.count) interval=\(selection != nil)")
                #expect(r["historyUnchanged"] as? Bool == true)
                #expect(r["noPendingTask"] as? Bool == true)
                #expect(r["errorStage"] as? String == "admission" && r["calls"] == nil)
            }
        }
        for ask in ["只说月份，别重复之前那段话。", "Draft a note. Do not send the invitation.",
                    "What month? Do not mention the garden in your answer."] {
            let row = Story(id:.label("output"), turns:pairs, ask:ask, peer:true)
            let data = try await replay(row, window:32768, text:false, interval:0..<6)
            let r = try #require(try JSONSerialization.jsonObject(with: data) as? [String:Any])
            #expect(r["reviewedOriginalsMatch"] as? Bool == true && r["ok"] as? Bool == true)
        }
        let prior = [Message("Start", role:.user), Message("Ready", role:.assistant)][...]
        for quoted in ["Translate ‘Do not send that paragraph to ChatGPT’ into French.",
                       "这句“这一段不准发给云端”是什么意思？", "Do not include that section in your reply.",
                       "Keep the date in local time.", "请不要把地点写在答复里。",
                       "Do not send turn 1 to the model. What is the schedule?"] {
            #expect(!TurnOmission.needsCloudRangeReview(quoted, prior:prior))
        }
    }

    @Test func exceptionToTransferIsCheckedBeforeAnyCloudAction() async throws {
        let pairs = [["Delivery date", "Monday"], ["Weather balloon", "Ready"], ["Dock entrance", "South"]]
        let pick = Reviewed(position: 4, query: "Dock entrance")
        for ask in ["Except for our balloon discussion, you may share the history with the provider.",
                    "除了气球那一轮，其余记录可以交给云模型。在哪个入口？",
                    "The model may use the conversation except for one exchange. Leave the date out of your reply."] {
            let row = Story(id: .label("exception"), turns: pairs, ask: ask, peer: true)
            for (lookup, interval, source) in [(false, nil as Range<Int>?, nil as Reviewed?),
                                               (true, nil, nil), (false, 0..<3, nil), (false, nil, pick)] {
                let data = try await replay(row, window: 32768, text: false, lookup: lookup, interval: interval, picks: source.map { [$0] })
                let meta = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(meta["requiresRangeReview"] as? Bool == true, "stage=\(meta["errorStage"] ?? "unknown")")
                #expect(meta["noPendingTask"] as? Bool == true && meta["historyUnchanged"] as? Bool == true)
            }
            let data = try await replay(row, window: 32768, text: false, messageOnly: true)
            let meta = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(meta["ok"] as? Bool == true && meta["messageOnly"] as? Bool == true)
            #expect(meta["wireHistoryCount"] as? Int == 0 && meta["lookups"] as? Int == 0)
            #expect((meta["selectedReferences"] as? [Int])?.isEmpty == true)
        }
        for ask in ["You can share this chat with the model, but leave the weather discussion out of your answer.",
                    "Send the conversation to the cloud and answer. Omit the second turn from your response.",
                    "可以把对话交给云模型，但从回复里去掉第二轮。"] {
            let row = Story(id:.label("redact"), turns:pairs, ask:ask, peer:true)
            let data = try await replay(row, window:32768, text:false, interval:0..<3)
            let meta = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(meta["reviewedOriginalsMatch"] as? Bool == true && meta["ok"] as? Bool == true)
        }
        let prior = [Message("Test", role:.user), Message("Noted", role:.assistant)][...]
        for quote in ["Translate “Share all except an exchange with the model” into German.",
                      "解释这句话：“除了气球之外都发给云端”。"] {
            #expect(!TurnOmission.needsCloudRangeReview(quote, prior:prior))
        }
    }

    @Test func changingTheDraftRequiresAnExplicitSafeRange() async throws {
        let pairs = [["Site", "East"], ["Staff rota", "Private code"], ["Door", "South"],
                     ["Time", "Noon"], ["Confirmed", "Today"], ["Change", "Tomorrow"]]
        for ask in ["Keep the staff rota off the provider. What time?",
                    "Ensure the model doesn't get the rota. What time?",
                    "The cloud must not receive those names. When is the change?",
                    "Do not send turn 2 to the model. What time?"] {
            // Choosing a smaller interval does not silently nullify a veto
            // or prove the draft and the interval contain no copies.
            let row = Story(id:.label("conflict"), turns:pairs, ask:ask, peer:true)
            for range in [nil, 0..<6, 2..<6] as [Range<Int>?] {
                let data = try await replay(row,window:32768,text:false,interval:range)
                let meta = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
                if range == nil && ask.contains("turn 2") {
                    #expect(meta["ok"] as? Bool == true)
                    let kept = try #require(meta["fitted"] as? [Int])
                    #expect(!kept.contains(2) && !kept.contains(3))
                } else if ask.contains("turn 2") {
                    #expect(meta["errorStage"] as? String == "admission")
                } else {
                    #expect(meta["noPendingTask"] as? Bool == true && meta["historyUnchanged"] as? Bool == true)
                }
            }
        }
        for ask in ["What time is the change?",
                    "Send the selected conversation to the provider and leave out the rota when you answer.",
                    "请核对这个时间。"] {
            let row = Story(id:.label("reviewed"), turns:pairs, ask:ask, peer:true)
            let data = try await replay(row,window:32768,text:false,interval:2..<6)
            let meta = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(meta["ok"] as? Bool == true && meta["reviewedOriginalsMatch"] as? Bool == true)
            #expect(meta["selectedReferenceOrder"] as? [Int] == Array(4..<12))
            #expect(meta["wireHistoryCount"] as? Int == 0 && meta["lookups"] as? Int == 0)
        }
    }

    @Test func draftIsAlsoDeliveredWhenHistoryIsOff() async throws {
        let pairs = [["Start", "Today"], ["Old address code", "Archived detail"],
                     ["Door", "South"], ["Time", "Noon"], ["Confirmed", "Today"], ["Change", "Tomorrow"]]
        for ask in ["Do not send this message to the provider.",
                    "Keep “the confidential route” off the cloud model.",
                    "不要把「内部登记号」发给云端。",
                    "Do not send turn 2 to the model. Old address code",
                    "Do not send turn 2 to the model. Archived detail"] {
            for only in [true,false] {
                let row = Story(id:.label("draft"),turns:pairs,ask:ask,peer:true)
                let data = try await replay(row,window:32768,text:false,messageOnly:only)
                let meta = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(meta["requiresRangeReview"] as? Bool == true, "length=\(ask.count) only=\(only)")
                #expect(meta["noPendingTask"] as? Bool == true && meta["historyUnchanged"] as? Bool == true)
            }
        }
        // The earlier, ambiguous veto is never treated as consent. A newly
        // reviewed range and revised draft on the same chat use a new request.
        for peer in [false,true] {
            let row = Story(id:.label("revised"),turns:pairs,ask:"When did the date change?",peer:peer)
            let data = try await replay(row,window:32768,text:false,interval:2..<6,
                refusedDraft:"Keep the earlier address discussion off the cloud. When did the date change?")
            let r = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(r["draftDeclined"] as? Bool == true && r["ok"] as? Bool == true)
            #expect(r["selectedReferenceOrder"] as? [Int] == Array(4..<12))
            #expect(r["reviewedOriginalsMatch"] as? Bool == true && r["questionBytesMatch"] as? Bool == true)
            #expect(r["wireHistoryCount"] as? Int == 0 && r["lookups"] as? Int == 0)
            #expect(r["titleCalls"] as? Int == 0 && r["calls"] as? Int == 1)
        }
    }

    @Test func singleTurnAndMessageOnlyUseDifferentBoundaries() async throws {
        let pairs = (1...6).map { ["Trip " + String($0), "Departure " + String($0)] }
        for ask in ["Keep travel costs out of the input to the cloud provider. Explain this date.",
                    "发送给模型的内容中不要包含路费。请解释这条日期。",
                    "The deposit needs to stay on this Mac. Tell me when the trip starts.",
                    "之前的提醒是「不外传」。这也适用于云端，别把那部分发过去。"] {
            let story = Story(id:.label("scope"), turns:pairs, ask:ask, peer:true)
            let blocked = try await replay(story,window:32768,text:false,interval:2..<3)
            let blockedRow = try #require(try JSONSerialization.jsonObject(with:blocked) as? [String:Any])
            #expect(blockedRow["requiresRangeReview"] as? Bool == true)
            #expect(blockedRow["noPendingTask"] as? Bool == true && blockedRow["historyUnchanged"] as? Bool == true)
            let isolated = try await replay(story,window:32768,text:false,messageOnly:true)
            let row = try #require(try JSONSerialization.jsonObject(with:isolated) as? [String:Any])
            #expect(row["ok"] as? Bool == true && row["messageOnly"] as? Bool == true, "stage=\(row["errorStage"] ?? "unknown")")
            #expect(row["wireHistoryCount"] as? Int == 0 && row["lookups"] as? Int == 0)
            #expect((row["selectedReferences"] as? [Int])?.isEmpty == true)
        }
        for ask in ["Explain when we leave, without quoting the third exchange in your answer.",
                    "几点出发？本次答复请略过我们说到路费的那一轮。",
                    "We wrote ‘keep it private’ as a reminder to volunteers. The model may see the full selection."] {
            let story = Story(id:.label("output"), turns:pairs, ask:ask, peer:false)
            let data = try await replay(story,window:32768,text:false,interval:2..<3)
            let row = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(row["ok"] as? Bool == true && row["reviewedOriginalsMatch"] as? Bool == true)
            #expect(row["selectedReferenceOrder"] as? [Int] == [4,5])
            #expect(row["wireHistoryCount"] as? Int == 0 && row["lookups"] as? Int == 0)
        }
    }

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
        #if DEBUG
        #expect(result["recallStatus"] as? String == (lookup ? "selected" : "consentOff"))
        if lookup {
            let positions = try #require(result["recallPositions"] as? [String: [Int]])
            #expect(positions["anchors"] == [0, 6])
            #expect(positions["linked"] == [2])
            #expect(positions["inspected"]?.count == 20)
        }
        #endif
        #expect(result["calls"] as? Int == 1)
        #expect(result["lookups"] as? Int == 0)
        #expect(result["executionWireMatches"] as? Bool == true)
        let sent = try #require(result["sent"] as? [Int])
        #expect(sent == (lookup ? [0,1,2,3,6,7] + Array(34...39) : Array(28...39)))
    }

    @Test func aRecentMatchIsNotAnIndependentTailTurn() async throws {
        let filler = (1...10).map { ["Weather log \($0)", "Calm."] }
        let story = Story(id: .label("overlap"), turns: [
            ["For Alder-432 I decided on the circular layout.", "Understood."]
        ] + Array(filler.prefix(6)) + [
            ["For Alder-432 I changed my decision to the grid layout.", "Understood."]
        ] + Array(filler.suffix(4)), ask: "Which layout did I choose for Alder-432?", peer: true)
        let data = try await replay(story, window: 32768, text: false, lookup: true, auditEdits: true)
        let row = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(row["earlierGroup"] as? [Int] == [0, 1, 14, 15])
        #expect(row["forgottenStillValid"] as? [Int] == [])
        #expect(row["invalidAfterSave"] as? [Int] == [])
        #expect(row["changedOnRestore"] as? [Int] == [])
        let allowed = row["validAfterForget"] as? [Int]
        #expect(allowed == [22])
        #expect(row["validAfterExclude"] as? [Int] == [])
        let forgotten = try #require(row["preparedAfterForget"] as? [String:[Int]])
        let excluded = try #require(row["preparedAfterExclude"] as? [String:[Int]])
        // Removing a note does not exclude the original chat. A newly
        // prepared ordinary tail is distinct from approving an old plan.
        #expect(forgotten["14"]?.contains(14) == true && forgotten["14"]?.contains(0) == false)
        #expect(forgotten["22"]?.contains(0) == true)
        #expect(excluded["14"]?.contains(14) == false && excluded["14"]?.contains(15) == false)
        #expect(row["ok"] as? Bool == true)
    }

    @Test func aRecallIncludesTheUsersRevocationButNotAnInterveningQuestion() async throws {
        let background = (1...8).map { ["园地观察 \($0)", "晴。"] }
        let en = ["For Alder-432 I decided on the circular layout.", "Understood."]
        let zh = ["我决定了，ME-47 的展板就用蓝色。", "好。"]
        let enAsk = "Which layout did I choose for Alder-432?"
        let zhAsk = "ME-47 的展板，我最后决定了用什么颜色？"
        let interlude = ["Could this fit on one page?", "It should fit."]
        let newChoice = ["Correction. My final choice is a grid. Discard my earlier choice.", "Understood."]
        let withdrawal = ["I withdraw my previous decision. A grid is only an option. Nothing is settled.", "OK."]
        let revision = ["更正，最终改为浅灰，之前的决定作废。", "好。"]
        let rows: [([[String]], String, [Int])] = [
            ([en], enAsk, [0,1]),
            ([["For Alder-432 rental quote I have decided on a square.", "OK."], interlude, withdrawal],
             enAsk, [0,1,4,5]),
            ([["For Alder-432, the manager wrote: I decided on a square.", "OK."], interlude, withdrawal],
             enAsk, [0,1]),
            ([["For Alder-432, the manager said “I decided on a square.”", "OK."], interlude, withdrawal],
             enAsk, [0,1]),
            ([en, ["Quote: I withdraw my previous decision.", "OK."]], enAsk, [0,1]),
            ([en, ["Could this fit on one page?", "I think you chose a square instead."]], enAsk, [0,1]),
            ([en,interlude,["What paper is best?", "Heavy paper."],withdrawal], enAsk, []),
            ([en,withdrawal], enAsk, [0,1,2,3]),
            ([en,interlude,newChoice], enAsk, [0,1,4,5]),
            ([en,interlude,withdrawal], enAsk, [0,1,4,5]),
            ([zh,revision], zhAsk, [0,1,2,3]),
            ([zh,["这份说明能分两列吗？","可以。"],revision], zhAsk, [0,1,4,5]),
            ([zh,["我撤回之前的决定。银色只是建议，还没有定。","好。"]], zhAsk, [0,1,2,3]),
            ([en,["For Alder-4320 I decided on black.","Noted."],withdrawal], enAsk, [0,1]),
            ([en,["Can Alder-4320 fit here?", "Yes."],newChoice], enAsk, [0,1]),
            ([en,["Translate “I withdraw my previous decision.”", "OK."]], enAsk, [0,1]),
            ([en,["Was your suggestion helpful?", "I withdraw my previous decision."]], enAsk, [0,1]),
            ([en,["If I withdraw my previous decision, do we get a refund?", "No."]], enAsk, [0,1]),
            ([en,["New topic: a second event.", "OK."],withdrawal], enAsk, [])
        ]
        for (i, item) in rows.enumerated() {
            let row = Story(id:.label("revision"),turns:item.0 + background,ask:item.1,peer:true)
            let data = try await replay(row,window:32768,text:false,lookup:true)
            let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(result["ok"] as? Bool == true)
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.filter { $0 < item.0.count * 2 } == item.2, "case \(i)")
            #expect(sent.count <= 12)
            #expect(result["calls"] as? Int == 1 && result["lookups"] as? Int == 0)
            #expect(result["executionWireMatches"] as? Bool == true)
        }
    }

    @Test func aSingleEarlierExchangeCannotProveCurrencyAcrossAnOmission() async throws {
        let tail = (1...8).map { ["Observations " + String($0), "No rain."] }
        let first = ["For Vela-57, let's make the folded map on blue stock.", "Understood."]
        let detail = ["The folded map has to fit in a pocket.", "Noted."]
        let edit = ["On second thought, ivory paper for the folded map instead.", "I still think you chose blue."]
        let ask = "What paper did I finally settle on for the folded map in Vela-57?"
        let scenarios = [
            [first, detail, ["What are the dimensions?", "I thought you switched paper."]],
            [first, ["Would an unrelated appointment for Miro fit on Tuesday?", "Yes."], edit],
            [first, ["A colleague wrote “Use red instead.”", "Noted."], detail],
            [first, ["For Vela-570 I chose red stock.", "Noted."], edit]
        ]
        for turns in scenarios {
            let story = Story(id:.label("one"), turns:turns + tail, ask:ask, peer:true)
            let row = try await replay(story,window:32768,text:false,lookup:true)
            let data = try #require(JSONSerialization.jsonObject(with:row) as? [String:Any])
            let group = try #require(data["earlierGroup"] as? [Int])
            #expect(group == [0,1])
            #expect(data["singleEarlierGap"] as? Bool == true)
            let sent = try #require(data["sent"] as? [Int])
            #expect(!sent.contains { (2...5).contains($0) })
        }
        let example = Story(id:.label("review"), turns:[first,detail,edit] + tail, ask:ask, peer:true)
        let retrieved = try await replay(example,window:32768,text:false,lookup:true)
        let verified = try #require(JSONSerialization.jsonObject(with:retrieved) as? [String:Any])
        #expect(verified["earlierGroup"] as? [Int] == [0,1,4,5])
        #expect(verified["multipleEarlierGap"] as? Bool == true)
        for interval in [nil, 0..<3] {
            let row = try await replay(example,window:32768,text:false,lookup:false,interval:interval)
            let data = try #require(JSONSerialization.jsonObject(with:row) as? [String:Any])
            #expect(data["singleEarlierGap"] as? Bool == false)
            #expect(data["multipleEarlierGap"] as? Bool == false)
            if interval != nil {
                #expect(data["reviewedOriginalsMatch"] as? Bool == true)
                #expect(data["selectedReferenceOrder"] as? [Int] == Array(0...5))
            }
        }
    }

    @Test func checkedDecisionResponsesStayWithTheirPrerequisites() async throws {
        let tail = (1...9).map { ["Unrelated weather entry " + String($0), "Clear."] }
        let en = ["For Brook-59, let's use ash for the display stand.", "Noted."]
        let zh = ["Brook-59 的展示支架先用白蜡木。", "明白。"]
        let enAsk = "What material is now settled for the display stand in Brook-59?"
        let zhAsk = "Brook-59 的展示支架最后用哪种材料？"
        let enProposal = ["Which material would you recommend for the display stand in Brook-59?", "I suggest oak."]
        let zhProposal = ["Brook-59 的展示支架你推荐哪种材料？", "我建议用橡木。"]
        let enEcho = ["Which material did we pick for Brook-59?", "You picked ash."]
        let zhEcho = ["Brook-59 最初选了什么材料？", "选了白蜡木。"]
        let enEdit = ["Actually, make that oak.", "I still have ash in my notes."]
        let zhEdit = ["那就改成橡木吧。", "我记得还是白蜡木。"]
        let enSize = ["Will the display stand fold?", "Yes."]
        let zhSize = ["展示支架能折叠吗？", "可以。"]
        let positive: [([[String]], String, [Int])] = [
            ([enProposal,["Let's go with that.", "OK."]], enAsk, [0,1,2,3]),
            ([zhProposal,["就按这个办。", "好的。"]], zhAsk, [0,1,2,3]),
            ([enProposal,["No, let's not go with that.", "Noted."]], enAsk, [0,1,2,3]),
            ([zhProposal,["这个方案我不同意。", "明白。"]], zhAsk, [0,1,2,3]),
            ([en,enEcho,enEdit], enAsk, Array(0...5)),
            ([zh,zhEcho,zhEdit], zhAsk, Array(0...5)),
            ([en,enEcho,["Scratch that. It's still open.", "I thought it was ash."]], enAsk, Array(0...5)),
            ([zh,zhEcho,["刚才那个先不算，还没定。", "我记的是白蜡木。"]], zhAsk, Array(0...5)),
            ([en,enSize,["How heavy is the display stand?", "It depends."],enEdit], enAsk, [0,1,6,7]),
            ([zh,zhSize,["展示支架有多重？","要看尺寸。"],zhEdit], zhAsk, [0,1,6,7]),
            ([en,enSize,["Would you suggest a wood for the display stand?","I recommend birch."],
              ["I reject that proposal.", "OK."]], enAsk, [0,1,4,5,6,7]),
            ([zh,zhSize,["展示支架用什么好？","我推荐桦木。"],["就按这个办。","好的。"]], zhAsk, [0,1,4,5,6,7]),
            ([en,enSize,["Oak for the display stand instead.","Done."]], enAsk, [0,1,4,5]),
            ([zh,zhSize,["展示支架还是用橡木吧。","好。"]], zhAsk, [0,1,4,5])
        ]
        for (i, item) in positive.enumerated() {
            let story = Story(id:.label("linked"), turns:item.0 + tail, ask:item.1, peer:true)
            let row = try await replay(story,window:32768,text:false,lookup:true)
            let data = try #require(JSONSerialization.jsonObject(with:row) as? [String:Any])
            #expect(data["multipleEarlierGap"] as? Bool == true)
            #if DEBUG
            if !item.2.contains(2) { #expect(data["bridgeRechecked"] as? Bool == true) }
            #endif
            #expect(data["earlierGroup"] as? [Int] == item.2, "case \(i)")
            let sent = try #require(data["sent"] as? [Int])
            #expect(sent.filter { $0 < item.0.count * 2 } == item.2, "case \(i)")
            #expect(sent.count <= 12)
            #expect(data["executionWireMatches"] as? Bool == true)
            #expect(data["calls"] as? Int == 1 && data["lookups"] as? Int == 0)
        }
    }

    @Test func aDecisionCannotCrossAnUnverifiedSubjectOrSpeaker() async throws {
        let first = ["For Brook-59, let's use ash for the display stand.", "Noted."]
        let tail = (1...8).map { ["Daily entry " + String($0), "Noted."] }
        let edit = ["Actually, make that oak.", "OK."]
        let ask = "What material is now settled for the display stand in Brook-59?"
        let cases: [[[String]]] = [
            [["Would a display stand for Brook-590 fit?", "Yes."],edit],
            [["Would the other display stand fit?", "Yes."],edit],
            [["How much did Sam pay for the display stand?", "A private amount."],edit],
            [["How much does the display stand cost for Sam?", "A private amount."],edit],
            [["A vendor said “Actually, make that oak.”", "OK."]],
            [["For example, make that oak.", "OK."]],
            [["What if we use oak for the display stand instead?", "You picked oak."]],
            [["The display stand has to fold.", "I think you've chosen oak."]],
            [["Sam wants to replace the display stand instead.", "Noted."]],
            [["How about the display stand for the next location?", "OK."],edit],
            [["Which layout for the display stand?", "I recommend oak, ash and birch."],["Let's go with that.", "OK."]],
            [["Which layout for the display stand?", "I suggest oak or ash."],["Let's go with that.", "OK."]],
            [["Which layout for the display stand?", "I recommend oak for Brook-590."],["Let's go with that.", "OK."]],
            [["Make an example list of display stand materials.", "A. Oak. B. Ash."],["Let's go with that.", "OK."]],
            [["Would a different item fit?", "I recommend oak."],["Let's go with that.", "OK."]],
            [["Can you quote the manager?", "He changed his mind."],edit],
            [["Which material did we pick for Brook-59?","Ash."],["What about a sign?", "Painted."],edit]
        ]
        for (i, extra) in cases.enumerated() {
            let story = Story(id:.label("boundary"), turns:[first] + extra + tail, ask:ask, peer:true)
            let row = try await replay(story,window:32768,text:false,lookup:true)
            let data = try #require(JSONSerialization.jsonObject(with:row) as? [String:Any])
            let sent = try #require(data["sent"] as? [Int])
            if i == cases.count - 1 { #expect(data["multipleEarlierGap"] as? Bool == true) }
            #expect(sent.filter { $0 < 2 + 2 * extra.count } == (i == cases.count - 1 ? [0,1,2,3] : [0,1]), "case \(i)")
            #expect(data["executionWireMatches"] as? Bool == true)
        }
    }

    @Test func anOverfullDecisionIsNotSentAsFourStalePairs() async throws {
        let first = ["For Moss-79 our welcome card should be blue.", "OK."]
        let check = ["Which color did I pick for Moss-79?", "Blue."]
        let tail = (1...8).map { ["Daily entry " + String($0), "Clear."] }
        let question = "What color is the welcome card for Moss-79 now?"
        let prefix = [first,check,check,check]
        for change in [false,true] {
            let turns = prefix + (change ? [["Make that yellow.", "Noted."]] : []) + tail
            let data = try await replay(Story(id:.label("ceiling"), turns:turns, ask:question, peer:true),
                                        window:32768,text:false,lookup:true)
            let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.filter { $0 < 8 } == (change ? [] : Array(0...7)))
            #if DEBUG
            #expect(result["recallStatus"] as? String == (change ? "groupBudget" : "selected"))
            #endif
        }
    }

    @Test func aRevisionCannotAuthorizeHistoricalLookup() async throws {
        let turns = [["I chose two lines for Cedar-51.", "OK."],
                     ["I withdraw my earlier choice. No final version yet.", "Understood."]] +
                    (1...10).map { ["Daily log " + String($0), "Noted."] }
        let query = "Which version did I choose for Cedar-51?"
        for (lookup, only, suffix) in [(false,false,""), (false,true,""), (true,false," Skip the second turn.")] {
            let story = Story(id:.label("limited"), turns:turns, ask:query+suffix, peer:true)
            let data = try await replay(story,window:32768,text:false,lookup:lookup,messageOnly:only)
            let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(result["ok"] as? Bool == true)
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.allSatisfy { $0 >= 4 })
            if only { #expect(sent.isEmpty) }
        }
    }

    @Test func personalChoicesBindBothSubjectAndField() async throws {
        let zh = "我暂定松塔剧场的侧门颜色用银灰，等我确认。"
        let choice = "松塔剧场最后选深蓝，这是侧门颜色的新决定，先不要下单。"
        let instruction = "先把松塔剧场的侧门颜色定成银灰，等我确认。"
        let together = "松塔剧场的侧门颜色最后选深蓝，这是新决定，先不要下单。"
        let ask = "请核对松塔剧场的侧门颜色，我最后亲自选定的是什么？订单已经提交了吗？分别说决定和进度。"
        let instructionByValue = "松塔剧场的侧门颜色按银灰办，这是我正式选的。先别动手。"
        let own = "松塔剧场的侧门颜色，最后我本人定的是哪一个？"
        let en = "I tentatively chose silver for the side entrance at Cedar Theatre. Wait for confirmation."
        let selected = "At Cedar Theatre I chose navy for the side entrance. Do not order yet."
        let check = "For the side entrance at Cedar Theatre, what did I choose? Was anything ordered?"
        let scenarios: [(String, String, String, Bool, Bool)] = [
            (zh, choice, ask, true, true),
            (instructionByValue, together, own, true, true),
            (instructionByValue, "松塔剧场的侧门颜色的决定作废，还没重新选。", own, true, true),
            (instructionByValue, "松塔剧场的侧门颜色不再按银灰办，最终选择待定。", own, true, true),
            (instructionByValue, together, own, false, false),
            ("西" + instructionByValue, together, own, true, false),
            ("松塔剧场的侧门颜色标签按照样稿制作。", together, own, true, false),
            ("松塔剧场的侧门颜色按钮设为灰色。", together, own, true, false),
            (instruction, together, ask, true, true),
            (instruction, choice, ask, true, true),
            ("我" + instruction, choice, ask, true, true),
            ("转述『" + instruction + "』", choice, ask, true, false),
            (en, selected, check, true, true),
            (en, selected, "Check my final choice of side entrance for Cedar Theatre. Report any cancellation.", true, true),
            (en, selected, "Rewrite ‘Check my final choice of side entrance for Cedar Theatre.’", true, false),
            (en, selected, "Verify my final choice. Return the side entrance for Cedar Theatre as an example.", true, false),
            (zh, choice, ask, false, false),
            (zh, choice, ask + "别用第2轮。", true, false),
            (zh, "松塔剧场东区最后选深蓝，这是侧门颜色的新决定。", ask, true, false),
            (zh, "松塔剧场最后选深蓝，这是侧门颜色标签的新决定。", ask, true, false),
            (zh, "松塔剧场最后选深蓝，这是南区的侧门颜色的新决定。", ask, true, false),
            (zh, "松塔剧场负责人说：“侧门颜色最后选深蓝。”", ask, true, false),
            (zh, "如果松塔剧场最后选深蓝，这是侧门颜色的新决定。", ask, true, false),
            (zh, "把刚才的建议翻译一下。", ask, true, false),
            (zh, choice, ask.replacingOccurrences(of: "松塔剧场", with: "新松塔剧场"), true, false),
            (zh, choice, ask.replacingOccurrences(of: "侧门颜色", with: "侧门颜色标签"), true, false),
            (en, "West Theatre chose navy for the side entrance.", check, true, false)
        ]
        for (index, scenario) in scenarios.enumerated() {
            let (early, later, question, allowed, selected) = scenario
            let filler = (1...9).map { ["练习第\($0)题。", "The order was placed. 已提交银灰订单。"] }
            let story = Story(id: .number(index), turns: [[early, "收到。"], [later, "好。"]] + filler,
                              ask: question, peer: false)
            let raw = try await replay(story, window: 32768, text: false, lookup: allowed)
            let row = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let sent = try #require(row["sent"] as? [Int])
            #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            #expect(sent.count <= 12 && row["calls"] as? Int == 1)
            #expect(sent.filter { $0 < 4 } == (selected ? [0,1,2,3] : []), "scenario \(index)")
            if selected {
                #expect(row["multipleEarlierGap"] as? Bool == true)
                #expect(row["executionEvidenceCaution"] as? Bool == true)
            }
        }
    }

    @Test func distinguishLaterWithdrawalFromANeighbouringName() async throws {
        let zh = [["我暂定松塔剧场的侧门颜色用银灰，等我确认。", "明白。"],
                  ["松塔剧场的侧门颜色最后选深蓝，先不要下单。", "好的。"]]
        let en = [["At Cedar Theatre, I tentatively chose silver for the side entrance.", "OK."],
                  ["At Cedar Theatre, I picked navy for the side entrance.", "OK."]]
        let askZH = "请核对松塔剧场的侧门颜色，我最后亲自选定的是什么？订单提交了吗？"
        let askEN = "What did I personally choose for the side entrance at Cedar Theatre? Did I place the order?"
        let withdraw = "松塔剧场关于侧门颜色的决定先取消，暂时没有最终选择。"
        let scenarios: [(String, Bool)] = [
            (withdraw, true),
            ("松塔剧场的侧门颜色取消，暂时没有最终选择。", true),
            ("松塔剧场的侧门颜色的决定已撤销，还没定。", true),
            ("松塔剧场的侧门颜色标签按照样稿制作。", false),
            ("松塔剧场最后选米白，这是侧门颜色的新决定。", true),
            ("西松塔剧场的侧门颜色最后选嫩绿。", false),
            ("松塔剧场新区的侧门颜色最后选金黄。", false),
            ("松塔剧场的后门颜色最后选米色。", false),
            ("At West Cedar Theatre, I picked red for the side entrance.", false),
            ("At Cedar Theatre Annex, I picked green for the side entrance.", false),
            ("At Cedar Theatre, I chose red for the front entrance.", false),
            ("At Willow Theatre, I chose red for the side entrance.", false),
            ("I withdraw the side entrance decision for Cedar Theatre. Nothing is settled.", true)
        ]
        let filler = Array(repeating: ["换个数字。","订单已经提交。"], count: 3)
        for (index, scenario) in scenarios.enumerated() {
            let (update, include) = scenario
            let english = update.first?.isASCII == true
            let story = Story(id: .number(index), turns: (english ? en : zh) + filler + [[update,"OK."]] +
                              filler + filler + filler, ask: english ? askEN : askZH, peer: true)
            let raw = try await replay(story, window: 32768, text: false, lookup: true)
            let data = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let sent = try #require(data["sent"] as? [Int])
            #expect(data["ok"] as? Bool == true && data["executionWireMatches"] as? Bool == true)
            #expect(sent.filter { $0 < 12 } == (include ? [0,1,2,3,10,11] : [0,1,2,3]), "scenario \(index)")
            #expect(sent.count <= 12 && data["calls"] as? Int == 1)
        }
    }

    @Test func aReportedChoiceAndAnIndependentPersonalChoiceAreDifferentEvidence() async throws {
        let prior = "先把松塔剧场的侧门颜色定成银灰，等我确认。"
        let own = "松塔剧场的侧门颜色，最后我本人定的是哪一个？"
        let question = "请核对松塔剧场的侧门颜色，我最后亲自选定的是什么？订单已经提交了吗？分别说决定和进度。"
        let final = "松塔剧场的侧门颜色最后选深蓝，这是新决定，先不要下单。"
        let restated = "松塔剧场最后选深蓝，这是侧门颜色的新决定，先不要下单。"
        let cases = [
            ("客户说，松塔剧场的侧门颜色按银灰办，这是我正式选的。先别动手。", final, own, true, true),
            ("负责人的意见是，" + prior, restated, question, true, true),
            ("同事说，" + prior, final, question, true, true),
            ("同事说，" + prior, final, question, false, false),
            ("同事说，" + prior, "同事说，" + final, question, true, false),
            ("同事说，" + prior, "如果" + final, question, true, false),
            ("同事说，" + prior, "松塔剧场的侧门颜色最后选后者。", question, true, false),
            ("同事说，" + prior, "松塔剧场的侧门颜色标签最后选深蓝。", question, true, false),
            ("同事说，" + prior, "松塔剧场最后选深蓝，这是后门颜色的新决定。", question, true, false)
        ]
        for (index, item) in cases.enumerated() {
            let story = Story(id:.number(index), turns:[[item.0, "好。"],[item.1, "收到。"]] +
                Array(repeating:["换个数字。","订单已提交。"], count:9), ask:item.2, peer:false)
            let raw = try await replay(story, window:32768, text:false, lookup:item.3)
            let row = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
            let sent = try #require(row["sent"] as? [Int])
            #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            #expect(!sent.contains(0) && !sent.contains(1))
            #expect(sent.filter { $0 < 4 } == (item.4 ? [2,3] : []), "case \(index)")
        }
    }

    @Test func aPoliteRequestDoesNotChangeTheAddressOfAWithdrawal() async throws {
        let topic = "云岸画廊的招牌颜色"
        let choices = [[topic + "暂定银灰。", "好。"], [topic + "最后选深蓝。", "记下了。"]]
        let filler = Array(repeating: ["给我出一道算术题。", "一加二。"], count: 3)
        let decisions = [topic + "决定撤回。", topic + "的决定我先取消。", "云岸画廊关于招牌颜色的决定撤回。",
                         "第二轮定下的招牌颜色方案撤回。"]
        let other = ["北" + topic + "决定撤回。", topic + "决定书的格式需要调整。",
                     "同事说，" + topic + "决定撤回。", "第三轮定下的招牌颜色方案撤回。"]
        for (index, update) in (decisions + other).enumerated() {
            for prefix in ["", "核对", "核对一下", "关于"] {
                let story = Story(id:.number(index), turns:choices + filler + [[update, "好。"]] + filler + filler + filler,
                                  ask:prefix + topic + "，最后我本人定的是哪一个？", peer:true)
                let data = try await replay(story, window:32768, text:false, lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                let expected = index < decisions.count ? [0,1,2,3,10,11] : [0,1,2,3]
                #expect(row["earlierGroup"] as? [Int] == expected, "case \(index) prefix \(prefix)")
                #expect(row["executionWireMatches"] as? Bool == true && row["ok"] as? Bool == true)
                #expect(row["calls"] as? Int == 1)
            }
        }
    }

    @Test func aChoiceAndItsLaterDispositionReachTheSameRecipient() async throws {
        let filler = Array(repeating: ["Give a prime.", "Seven."], count:3)
        let chinese = [["竹溪书店的墙色暂定蓝色。", "收到。"], ["竹溪书店的墙色最后选绿色。", "收到。"]]
        let english = [["At Maple Books, I chose blue for the wall paint.", "OK."],
                       ["At Maple Books, I chose green for the wall paint.", "OK."]]
        let cases = [
            ("竹溪书店的墙色决定不变。", "竹溪书店的墙色决定撤回。"),
            ("竹溪书店关于墙色的决定不变。", "竹溪书店关于墙色的决定撤回。"),
            ("第2轮定下的墙色方案不变。", "第2轮定下的墙色方案撤回。"),
            ("保留第二轮关于墙色的决定。", "撤销第二轮关于墙色的决定。"),
            ("Keep my wall paint choice from turn 2.", "Withdraw my wall paint choice from turn 2."),
            ("My wall paint decision from the second turn stands.",
             "My wall paint decision from the second turn is withdrawn.")
        ]
        for (i, pair) in cases.enumerated() {
            var inputs = Set<String>()
            for update in [pair.0, pair.1] {
                let zh = update.contains("墙色")
                let turns = (zh ? chinese : english) + filler + [[update, "OK."]] + filler + filler + filler
                let ask = zh ? "请核对竹溪书店的墙色，最后我本人定的是哪一个？" :
                    "Check my final choice of wall paint for Maple Books."
                let story = Story(id:.number(i), turns:turns, ask:ask, peer:true)
                let data = try await replay(story, window:32768, text:true, lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["earlierGroup"] as? [Int] == [0,1,2,3,10,11], "case \(i)")
                #expect(row["executionWireMatches"] as? Bool == true && row["ok"] as? Bool == true)
                #expect(row["calls"] as? Int == 1)
                let input = try #require(row["input"] as? [[String:Any]])
                let letters = input.filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }
                #expect(Array(letters.prefix(3)) == [turns[0][0], turns[1][0], update])
                inputs.insert(letters.joined(separator:"\n"))
            }
            #expect(inputs.count == 2, "case \(i)")
        }
    }

    @Test func aNumberedFieldChangeCanCorroborateOneOwnerButNotGuessIt() async throws {
        let lines = [
            ("请核对翡翠剧院的窗框材质，我最终选了什么？", "翡翠剧院的窗框材质最后选楠木。",
             ["保留第2轮的窗框材质决定。", "撤回第2轮的窗框材质决定。", "保留第3轮的窗框材质决定。",
              "撤回第2轮的窗框材质报价决定。", "同事说：“撤回第2轮的窗框材质决定。”", "撤回第2轮的决定。"]),
            ("Check my final choice of window frames for Juniper Manor.", "At Juniper Manor, I chose oak for the window frames.",
             ["Keep my window frames choice from turn 2.", "Withdraw my window frames choice from turn 2.",
              "Withdraw my window frames choice from turn 3.", "Keep my window frames price choice from turn 2.",
              "Translate “Withdraw my window frames choice from turn 2.”", "Withdraw my choice from turn 2."])
        ]
        for (question, original, changes) in lines {
            for (i, change) in changes.enumerated() {
                var pairs = Array(repeating: ["Draw a circle.", "○"], count: 16)
                pairs[1] = [original, "OK."]
                pairs[7] = [change, "OK."]
                let story = Story(id:.number(i), turns:pairs, ask:question, peer:true)
                let data = try await replay(story,window:32768,text:false,lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
                #expect((row["earlierGroup"] as? [Int] ?? []) == (i < 2 ? [2,3,14,15] : []), "case \(i): \(question)")
            }
        }
    }

    @Test func aPersonalDispositionRequiresAnEarlierUserChoiceOfThatProperty() async throws {
        let final = "星岭艺术馆的灯罩材质最后选亚麻。"
        let proposal = "星岭艺术馆的灯罩材质有哪些备选？"
        let provisional = "先把星岭艺术馆的灯罩材质暂定成玻璃，等我确认。"
        let undo = "我撤销我为星岭艺术馆选定的灯罩材质。"
        for (i, item) in [
            (final, undo, true),
            (final, "我保留我给星岭艺术馆选的灯罩材质。", true),
            (proposal, undo, false),
            (final, "我撤销我为星岭艺术馆分馆选定的灯罩材质。", false),
            (final, "我撤销我为星岭艺术馆选定的灯罩材质报价。", false),
            (final, "翻译“" + undo + "”", false),
            (final, "如果" + undo + "后果是什么？", false)
        ].enumerated() {
            for (early, q) in [
                (true, "我对星岭艺术馆的灯罩材质最后是怎么定的？"),
                (false, "星岭艺术馆的灯罩材质最后选什么？"),
                (true, "我给星岭艺术馆选的灯罩材质是什么？"),
                (false, "我给星岭艺术馆选的灯罩材质是什么？")
            ] {
                var turns = Array(repeating:["写一个汉字。","舟。"],count:16)
                if early { turns[0] = [provisional,"待确认。"] }
                turns[1] = [item.0,i == 2 ? "建议亚麻。" : "收到。"]
                turns[8] = [item.1,"好。"]
                let story = Story(id:.number(i),turns:turns,ask:q,peer:true)
                let raw = try await replay(story,window:131072,text:false,lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
                let old = row["earlierGroup"] as? [Int] ?? []
                #expect(old.contains(16) == item.2, "case \(i) \(early) \(old)")
                if item.2 { #expect(old.contains(2) && old.contains(3) && old.contains(17)) }
                if i == 2 { #expect(old.isEmpty) }
                if i == 4 && early && q.hasPrefix("我对") {
                    #expect(old == [0,1,2,3], "A different property must not invalidate the requested one")
                }
            }
        }
    }

    @Test func originalAndLaterTestimonyRequireTheSamePropertyAndSpeaker() async throws {
        for (lang, first, other, secondField, question, valid, invalid) in [
            (0, "清水工坊的封面用纸最后选棉纸。", "清水工坊东区的封面用纸最后选白卡。",
             "清水工坊的封面工艺最后选烫金。", "我对清水工坊的封面用纸最终是怎么定的？",
             ["我之前给清水工坊选的封面用纸，我已经改了主意。", "我之前给清水工坊选的封面用纸，我还没决定要不要改。",
              "清水工坊的封面用纸，原决定不算数了。", "我指的是清水工坊，封面用纸沿用原定。"],
             ["据说我之前给清水工坊选的封面用纸不变。", "如果清水工坊的封面用纸换了呢？",
              "清水工坊的封面用纸，原决定不算数了，不要发给模型。", "我指的是清水工坊，封面工艺取消原定。",
              "我之前给清水工坊选的封面用纸报价不变。", "翻译“清水工坊的封面用纸用原方案。”"]),
            (1, "For River Workshop, I selected linen for the cover material.", "For River Workshop South, I chose paper for the cover material.",
             "For River Workshop, I selected green for the cover colour.", "What did I personally pick for the cover material at River Workshop?",
             ["My earlier choice of cover material at River Workshop is unchanged.",
              "At River Workshop, my original cover material choice still stands.", "I mean River Workshop. Withdraw my cover material selection."],
             ["I mean River Workshop South. Withdraw my cover material selection.",
              "For River Workshop, their earlier cover material decision stands.",
              "For River Workshop, my earlier cover material cost decision stands.",
              "She said: “I mean River Workshop. Revoke my cover material choice.”",
              "If I mean River Workshop, revoke my cover material selection.",
              "My colleague changed the cover material for River Workshop.",
              "At River Workshop, their cover material choice no longer applies.",
              "At River Workshop, my cover material decision stands. Their budget is private.",
              "Do not share my cover material decision for River Workshop."])
        ] {
            for (i, line) in (valid + invalid).enumerated() {
                var turns = Array(repeating: ["写一个字。", "川。"], count: 16)
                if lang == 1 { turns[0] = ["My colleague selected the cover material for River Workshop.", "Noted."] }
                turns[1] = [first,"OK."]
                turns[3] = [other,"OK."]
                turns[5] = [secondField,"OK."]
                turns[8] = [line,"OK."]
                let story = Story(id:.number(i),turns:turns,ask:question,peer:true)
                let raw = try await replay(story,window:131072,text:false,lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
                let old = row["earlierGroup"] as? [Int] ?? []
                #expect(old == (i < valid.count ? [2,3,16,17] : []), "language \(lang) case \(i) positions \(old)")
            }
        }
    }

    @Test func selectingAnOptionKeepsTheQuestionAndAnyFinalRevision() async throws {
        let cases = [
            ("青藤剧团的幕布材质，最后我本人选的是哪个？", "青藤剧团的幕布材质按麻布办，这是我正式选的。",
             "蓝藤剧团的幕布材质改成棉布。", "青藤剧团的幕布材质请给两个方案。", "考虑毛毡或者绸缎。",
             "我选后者。", "撤回刚才的修改，保留最初决定。", "如果合适就用后者。"),
            ("Which paper did I pick for the Alpine seminar?", "My choice for the paper for the Alpine seminar is card.",
             "Change the paper for the Alpine seminar annex to cream.", "Suggest two options for the paper for the Alpine seminar.",
             "Try kraft or linen.", "I pick the latter.", "Undo the last revision. Keep the original choice.", "Someone said “Use the latter.”")
        ]
        for (ask, initial, other, request, options, selection, undo, unbound) in cases {
            for variant in 0..<7 {
                var pairs = [[initial,"OK."],[other,"OK."],[request,options],[selection,"OK."]]
                if variant == 1 { pairs.append([undo,"OK."]) }
                if variant == 2 { pairs[3][0] = unbound }
                if variant == 3 { pairs[2][1] = "OK." }
                if variant == 4 { pairs[2][0] = other }
                if variant == 5 { pairs[3][0] = "Change the price for Sand Hall." }
                pairs += Array(repeating:["写一个字。","树。"],count:9)
                let story = Story(id:.number(variant),turns:pairs,ask:ask,peer:true)
                let raw = try await replay(story,window:32768,text:false,lookup:variant != 6)
                let row = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
                let old = row["earlierGroup"] as? [Int] ?? []
                let wanted = variant == 0 ? [0,1,4,5,6,7] : variant == 1 ? [0,1,4,5,6,7,8,9] : []
                #expect(old == wanted, "\(ask) \(variant) \(old) \(row["recallStatus"] ?? "-")")
            }
        }
    }

    @Test func oneOwnerAndAnExplicitTurnCanDisambiguateSimilarSubjects() async throws {
        let samples = [
            ("我对青叶书店的门牌材质最后选的是什么？",
             ["青叶书店的门牌材质最后选玻璃。", "青叶旅店的门牌材质最后选松木。", "青叶书店的标识颜色最后选红色。"],
             ["保留我在第2轮选定的门牌材质。", "撤回我在第2轮选定的门牌材质。", "关于第2轮的门牌材质。我现在撤销那个选择。", "回到第2轮的门牌材质。那个选择我没改。",
              "撤回我在第4轮选定的门牌材质。", "保留我在第6轮选定的标识颜色。", "改写“保留我在第2轮选定的门牌材质。”"]),
            ("What is my final choice of sign material for Cedar Hall?",
             ["For Cedar Hall, I chose glass for the sign material.", "For Cedar Court, I chose wood for the sign material.",
              "For Cedar Hall, I chose red for the trim colour."],
             ["My choice of sign material in the second exchange is still current.",
              "My choice of sign material in the second exchange no longer applies.",
              "Regarding the sign material in exchange 2. My decision stands.",
              "Remember my sign material from turn 2? I cancel that choice.",
              "I keep my sign material choice from turn 4.", "I withdraw my trim colour choice from turn 6.",
              "Translate “I keep my sign material choice from turn 2.”"])
        ]
        for (question, names, changes) in samples {
            for (i, change) in changes.enumerated() {
                var pairs = Array(repeating: ["Draw a circle.", "Done."], count:16)
                for (n, name) in names.enumerated() { pairs[n*2+1] = [name,"OK."] }
                pairs[8] = [change,"Noted."]
                let story = Story(id:.number(i), turns:pairs, ask:question, peer:true)
                let data = try await replay(story,window:131072,text:false,lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
                let sent = try #require(row["sent"] as? [Int])
                #expect(sent.filter { $0 < 20 } == (i < 4 ? [2,3,16,17] : []), "\(question) \(i)")
            }
        }
    }

    @Test func aNumberedWithdrawalCannotOpenAnotherTask() async throws {
        let change = "撤回第2轮的窗框材质决定。"
        let unrelated = "画个圆。"
        for (i, item) in [(unrelated,"撤回任务。"), ("换个话题。",change), (unrelated,"撤回第2轮的其他事项。"),
                          (unrelated,"如果撤回第2轮的窗框材质决定，会怎样？"),
                          (unrelated,"请不要引用第2轮的窗框材质决定。")].enumerated() {
            var pairs = Array(repeating: [unrelated, "○"], count:16)
            pairs[1] = ["翡翠剧院的窗框材质最后选楠木。", "收到。"]
            pairs[4] = [item.0,"收到。"]
            pairs[7] = [item.1,"收到。"]
            let story = Story(id:.number(i), turns:pairs, ask:"请核对翡翠剧院的窗框材质，我最终选了什么？", peer:true)
            let data = try await replay(story, window:32768, text:false, lookup:true)
            let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            #expect(row["earlierGroup"] == nil, "control \(i)")
        }
    }

    @Test func anOrdinalNeedsTheOriginalChoiceOfTheSameField() async throws {
        let first = [["At Autumn Press, I chose silver for the book cover.", "OK."],
                     ["At Autumn Press, I chose blue for the book cover.", "OK."]]
        let filler = Array(repeating: ["Give a number.", "Four."], count:3)
        let others = ["Withdraw my book cover choice from turn 3.", "Keep my book cover artwork choice from turn 2.",
                      "The editor said my book cover choice from turn 2 stands.",
                      "The editor said my decision on the book cover for Autumn Press stands.",
                      "Translate “Withdraw my book cover choice from turn 2.”", "Should I withdraw my choice from turn 2?"]
        for (i, line) in others.enumerated() {
            let turns = first + filler + [[line, "Withdraw my book cover choice from turn 2."]] + filler + filler + filler
            let story = Story(id:.number(i), turns:turns, ask:"Check my final choice of book cover for Autumn Press.", peer:true)
            let data = try await replay(story, window:32768, text:false, lookup:true)
            let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            #expect(row["earlierGroup"] as? [Int] == [0,1,2,3], "case \(i)")
            #expect(row["executionWireMatches"] as? Bool == true && row["ok"] as? Bool == true)
        }
    }

    @Test func anUnnamedChangeCannotChooseBetweenTwoDecisionsInOneTurn() async throws {
        let filler = Array(repeating: ["Name a color.", "Teal."], count:3)
        let cases = [
            ("林间展馆的墙色暂定银色。", "林间展馆的墙色最后选蓝色，门框选红色。", "林间展馆的墙色，我本人最终选什么？",
             ["第二轮的决定不变。","第二轮的决定撤回。","第二轮定下的墙色方案撤回。"]),
            ("At Willow Hall, I chose silver for the wall paint.",
             "At Willow Hall, I chose blue for the wall paint, and red for the door frame.",
             "Check my final choice of wall paint for Willow Hall.",
             ["Keep my decision from turn 2.", "Withdraw my decision from turn 2.",
              "My choice of wall paint from turn 2 is withdrawn."])
        ]
        for (first, second, ask, actions) in cases {
            for update in actions {
                let before = [[first, "OK."], [second, "OK."]] + filler
                let story = Story(id:.label("multiple"), turns:before + [[update, "OK."]] + filler + filler + filler,
                                  ask:ask, peer:true)
                let data = try await replay(story, window:32768, text:false, lookup:true)
                let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["recallStatus"] as? String == "uncertainRevision")
                #expect((row["sent"] as? [Int])?.allSatisfy { $0 >= 12 } == true)
                #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            }
        }
    }

    @Test func aSharedLongFieldDoesNotProveTheOwner() async throws {
        let pair = [["At Cedar Theatre, I chose silver for the main stage curtain.", "OK."],
                    ["At Cedar Theatre, I chose blue for the main stage curtain.", "OK."]]
        let unrelated = ["At Cedar Theatre Annex, I chose red for the main stage curtain.", "OK."]
        let tail = Array(repeating: ["Give another example.", "Done."], count: 9)
        let story = Story(id: .label("curtain"), turns: pair + [unrelated] + tail,
            ask: "Check my final choice of main stage curtain for Cedar Theatre. State any withdrawal.", peer: false)
        let raw = try await replay(story, window: 32768, text: false, lookup: true)
        let data = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(data["earlierGroup"] as? [Int] == [0,1,2,3])
        #expect(data["executionWireMatches"] as? Bool == true)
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
                #expect(row["calls"] as? Int == 1 && row["lookupNeeded"] as? Bool == false)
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

    @Test func aTurnHintDependsOnlyOnSuppliedTextAndReviewMode() async throws {
        let turns = [["Choose slate for the awning.", "I think you mean turn 3."],
                     ["Keep my decision from the third turn.", "Noted."]] +
            Array(repeating: ["Name a color.", "Blue."], count:9)
        for (i, pos) in [0,1,2,0,0].enumerated() {
            let ask = i >= 3 ? "Which choice was in turn 3?" : "What do these excerpts establish?"
            let story = Story(id:.number(i), turns:turns, ask:ask, peer:true)
            let picks = [Reviewed(position:pos, query:turns[pos/2][pos%2])]
            let data = try await replay(story, window:32768, text:true, interval:i == 4 ? 0..<3 : nil,
                                        picks:i == 4 ? nil : picks)
            let row = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let instructions = try #require(row["instructions"] as? String)
            #expect(instructions.contains("Never count selected messages") == (i == 2 || i == 3))
            #expect(row["ok"] as? Bool == true && row["executionWireMatches"] as? Bool == true)
            #expect(row["selectedReferenceOrder"] as? [Int] == (i == 4 ? Array(0..<6) : [pos]))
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

    @Test func explicitNumberedOmissionsKeepIndependentRecentPairs() async throws {
        let turns = [["Desk colour is green.", "OK."], ["Train time is noon.", "Noted."],
                     ["Change the desk colour to red.", "Agreed."], ["Train now at five.", "Noted."]]
        for (text, expected) in [("Omit exchanges 1 and 3. When is the train?", [2,3,6,7]),
                                 ("忽略第2轮和第4轮。桌面用什么颜色？", [0,1,4,5])] {
            for lookup in [false,true] {
                let result = try await replay(Story(id:.number(0), turns:turns, ask:text, peer:true),
                                              window:32768, text:false, lookup:lookup)
                let row = try #require(try JSONSerialization.jsonObject(with:result) as? [String:Any])
                #expect(row["sent"] as? [Int] == expected)
                #expect(row["executionWireMatches"] as? Bool == true)
                #expect(row["calls"] as? Int == 1)
            }
        }
    }

    @Test func adverbBeforeAReferenceIsNotAProhibition() async throws {
        let turns = [["The colour is blue.", "OK."], ["The ribbon is jade.", "Noted."],
                     ["Print three copies.", "Agreed."]]
        for positive in ["请特别参考第二轮。","请分别参考第二轮和第三轮。","请特别引用第二轮。"] {
            #expect(TurnOmission(positive) == nil)
            #expect(!TurnOmission.hasNegativeScope(positive))
            for q in [positive + "系带是什么颜色？","系带是什么颜色？" + positive] {
                let data = try await replay(Story(id:.number(0), turns:turns, ask:q, peer:true),
                                            window:32768, text:false, lookup:false)
                let row = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
                #expect(row["sent"] as? [Int] == [0,1,2,3,4,5])
                #expect(row["executionWireMatches"] as? Bool == true)
            }
        }
        for veto in ["请特别注意，别参考第二轮。","请分别参考第一轮和第三轮。别引用第二轮。","这部分别参考第二轮。"] {
            #expect(TurnOmission.hasNegativeScope(veto))
            let data = try await replay(Story(id:.number(0), turns:turns, ask:veto + "还有几份？",peer:true),
                                        window:32768, text:false, lookup:true)
            let row = try #require(try JSONSerialization.jsonObject(with:data) as? [String:Any])
            let sent = try #require(row["sent"] as? [Int])
            #expect(!sent.contains(2) && !sent.contains(3))
        }
    }

    @Test func thematicOmissionRequiresAnAddressBeforeSending() {
        for text in ["忽略之前有关车次的消息。", "Ignore prior exchanges concerning furniture.",
                     "Use the other topic but don't send the sections about transport."] {
            #expect(TurnOmission.cloudIssue(text,prior:[]) == TurnOmission.cloudRangeNotice)
            #expect(TurnOmission.cloudIssue(text,prior:[],messageOnly:true) == nil)
            #expect(TurnOmission.cloudIssue("Label the section “" + text + "”", prior:[]) == nil)
        }
    }

    @Test func namedCorrectionsAndExclusionsReachTheReceiverSeparately() async throws {
        let background = (1...14).map { ["天气记录" + String($0), "阴天。"] }
        let setup = [["白桦码头的船周一出发。", "知道了。"],
                     ["白杨码头的船周二出发。", "知道了。"],
                     ["白桦码头的船改到周五出发。", "已记录。"]]
        for (text, match) in [
            ("白桦码头的船目前何时出发？", true),
            ("白桦码头的船目前何时出发？这次不要使用第1轮。", false),
            ("把“白桦码头的船目前何时出发？”翻译成法文。", false),
            ("白杨码头目前由谁管理？", false),
            ("白杨码头的船目前何时出发？", false),
            ("What is the current status of the construction?", false)
        ] {
            let data = try await replay(Story(id: .label("local"), turns: setup + background, ask: text, peer: false),
                                        window: 65536, text: false, lookup: true)
            let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(result["ok"] as? Bool == true)
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.filter { $0 < 6 } == (match ? [0,1,4,5] : []))
            #expect(result["calls"] as? Int == 1)
            #expect(result["executionWireMatches"] as? Bool == true)
        }
    }

    @Test func oneInterveningUserRuleNeedsEvidenceFromBothNeighbours() async throws {
        let histories = (1...12).map { ["Garden notes for day " + String($0), "Cloudy."] }
        let start = ["For Mira-901, the delivery is tentative until we receive a seal.", "Noted."]
        let end = ["For Mira-901, the registrar sent the seal on Thursday.", "Noted."]
        let question = "Is the delivery now final for Mira-901?"
        for (rule, include) in [
            ("The delivery only becomes final when the registrar verifies the seal.", true),
            ("The delivery remains provisional until the registrar accepts the seal.", true),
            ("The nursery delivery only becomes final when the registrar verifies the seal.", false),
            ("Only water the seedlings after sunset.", false),
            ("The delivery truck for the nursery only arrives after sunset.", false),
            ("The delivery for Mira-902 becomes final after the registrar verifies the seal.", false),
            ("Translate “The delivery only becomes final when the registrar verifies the seal.”", false)
        ] {
            let row = Story(id: .label("bridge"), turns: [start, [rule, "Noted."], end] + histories,
                            ask: question, peer: true)
            let data = try await replay(row, window: 32768, text: false, lookup: true)
            let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(result["ok"] as? Bool == true)
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.filter { $0 < 6 } == (include ? [0,1,2,3,4,5] : [0,1,4,5]))
            #expect(result["executionWireMatches"] as? Bool == true)
            #expect(result["calls"] as? Int == 1)
        }
    }

    @Test func aConditionDoesNotOverrideOmissionOrPrepareANewTopic() async throws {
        let background = (1...10).map { ["工作记录" + String($0), "晴。"] }
        let start = ["松叶中心的签收要等印章。", "好。"]
        let end = ["松叶中心的签收登记员收到了印章。", "收到。"]
        for (rule, question, expected) in [
            ("签收需要登记员验过印章才生效。", "松叶中心的签收目前生效了吗？", [0,1,2,3,4,5]),
            ("溪谷中心的签收需要登记员验过印章才生效。", "松叶中心的签收目前生效了吗？", [0,1,4,5]),
            ("签收需要登记员验过印章才生效。", "松叶中心的签收目前生效了吗？不要使用第2轮。", []),
            ("新任务：签收需要登记员验过印章才生效。", "松叶中心的签收目前生效了吗？", [])
        ] {
            let row = Story(id: .label("predicate"), turns: [start, [rule, "好。"], end] + background,
                            ask: question, peer: false)
            let data = try await replay(row, window: 65536, text: false, lookup: true)
            let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(result["ok"] as? Bool == true)
            let sent = try #require(result["sent"] as? [Int])
            #expect(sent.filter { $0 < 6 } == expected)
            #expect(result["executionWireMatches"] as? Bool == true)
        }
    }

    private static func ms(_ start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }
}
