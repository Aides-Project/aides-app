#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

// Supply clean <manifest-id>.zip files via AIDES_PERSONAL_ARCHIVES. The only
// provider is a TLS fixture. No account, production catalogue or OS clock change.
private let archivePath = ProcessInfo.processInfo.environment["AIDES_PERSONAL_ARCHIVES"]
private let feedURL = "https://origin.test/feed"
private final class PersonalBundle: NSObject {}

private struct PersonalWorkspace: Sendable {
    let service: AidesService
    let area: UUID
    let user: UUID
    let peer: UUID
    let delivery: ComponentDelivery
    let model: ModelProfile
    let translator: ModelProfile

    var registry: ComponentRegistry { ComponentRegistry(workspace: service.host.directory) }
    var latest: @Sendable () async -> ServerState { { await service.store.snapshot() } }
    var models: ModelGateway {
        ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                     localModels: service.localModels, client: ModelClient())
    }

    static func run(_ test: (Self, URL, Process) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let site = Process(), portPipe = Pipe()
        site.executableURL = URL(filePath: "/usr/bin/python3")
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/rss.py")
        site.arguments = ["-I", script.path]
        site.currentDirectoryURL = root
        site.standardOutput = portPipe
        try site.run()
        defer { if site.isRunning { stopLoopbackServer(site) } }
        let line = String(decoding: portPipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let transport = ServiceTransport(loopbackTestAnchor: try Data(contentsOf: root.appending(path: "ca.der")), port: port)
        let runner = Bundle(for: PersonalBundle.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AidesComponentRunner")
        let delivery = ComponentDelivery(transport: { _ in throw ComponentAdapterError.denied },
            testRunnerURL: runner, testHostHandler: { request in
                switch request.capability {
                case "sync": return try await SyncHost.execute(request, adapters: [RSSService.self], transport: transport)
                case "service": return try await ServiceHost.execute(request, adapters: [RSSService.self], transport: transport)
                case "model": return try await ModelHost.execute(request)
                default: throw ComponentAdapterError.denied
                }
            })
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host)
        let user = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let area = Area(name: "Reading", icon: .book, sortOrder: 0)
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        let translator = ModelProfile(name: "Glossary", kind: .mock, endpoint: "", model: "translation-fixture")
        let workspace = Self(service: service, area: area.id, user: user, peer: peer, delivery: delivery,
                             model: model, translator: translator)
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.models = [model, translator]
            state.contextRevision = state.contextRevision ?? 0
            var profile = DeviceProfile(user, alias: "Host", enabled: false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = user
            state.devices?.profiles = [profile]
            state.revise()
        }
        for id in ["rss", "translator", "journal", "habits", "time-tracker"] {
            try await workspace.install(id)
        }
        try await test(workspace, root, site)
    }

    @discardableResult
    func manage(_ action: String, _ fields: [String: CJ]) async throws -> CJ {
        var payload = fields
        payload["action"] = .string(action)
        payload["revision"] = .int(await latest().contextRevision ?? 0)
        if action == "bind" || action == "automate" { payload["hostCapabilities"] = HostCapability.advertisement }
        return try await OperationGateway(registry: registry).manage(.object(payload), device: user, service: service)
    }

    func install(_ id: String) async throws {
        let folder = URL(filePath: try #require(archivePath))
        let archive = try ComponentArchive.unpack(Data(contentsOf: folder.appending(path: id + ".zip")))
        let installed = try await service.installFixtureArchive(archive, as: user)
        let package = try #require(await latest().installed?[installed.uuidString])
        try #require(package.manifest.id == id)
        let key = CJ.string(package.storageKey)
        let workspace = try #require(await latest().workspaceID)
        try await manage("join", ["area": .id(area), "workspaceID": .id(workspace), "installation": key,
                                  "generation": .id(try #require(package.generation))])
        // Only the local tracker belongs to this workflow. Never attach its
        // grant to the additional Toggl skill or view shipped in newer ZIPs.
        let local = ["time-tracker": "tracker", "translator": "translation"][id] ?? id
        let entry = try #require(package.manifest.connectors?.first { $0.id == local })
        let definition = try #require(package.definitions?[entry.entry])
        var fields: [String: CJ] = ["installation": key, "area": .id(area), "kind": .string("connector"),
            "entry": .string(entry.id), "eligible": .bool(true), "manual": .bool(true)]
        var ops = try #require(definition["operations"]?.list.compactMap { $0["id"] })
        if id == "translator" { ops = [.string("translate-text")] }
        if id == "rss" { fields["resources"] = .array([.string(feedURL)]) }
        fields["operations"] = .array(ops)
        if definition["datasets"]?.list.isEmpty == false {
            let created = try await manage("createDataset", ["area": .id(area), "installation": key,
                "entry": .string(entry.id), "name": .string(package.manifest.name)])
            fields["dataset"] = .id(try created.identifier("dataset"))
        }
        try await manage("bind", ["binding": .object(fields)])
        let connector = try await binding(.connector, entry.id)
        for (kind, child) in package.manifest.entries where kind == .skill || kind == .view {
            guard child.requires == ["connector:" + entry.id] else { continue }
            try await manage("bind", ["binding": .object(["area": .id(area), "installation": key,
                "kind": .string(kind.rawValue), "entry": .string(child.id), "connector": .id(connector.id)])])
        }
    }

    func binding(_ kind: EntryKind, _ entry: String) async throws -> ComponentBinding {
        let state = await latest()
        return try #require(state.bindings?.first { $0.kind == kind && $0.entry == entry && $0.area == area })
    }

    func page(_ page: ComponentBinding, _ op: String, _ input: [String: CJ], source: String? = nil,
              allow: Bool? = nil, device: UUID? = nil) async throws -> CJ {
        let key = UUID()
        var p: [String: CJ] = ["action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
            "presentationVersion": .int(4), "area": .id(area), "binding": .id(page.id), "version": .int(page.version),
            "operation": .string(op), "input": .object(input), "readOnly": .bool(source != nil), "requestID": .id(key)]
        p["source"] = source.map(CJ.string)
        var reply = try await service.invokePage(.object(p), device: device ?? user, delivery: delivery)
        if let allow {
            try #require(reply["status"] == .string("waiting"))
            p["action"] = .string("approve")
            p["approval"] = .id(key)
            p["allow"] = .bool(allow)
            reply = try await service.invokePage(.object(p), device: device ?? user, delivery: delivery)
            if !allow {
                try #require(reply["status"] == .string("denied"))
                return .null
            }
        }
        try #require(reply["status"] == .string("ok"))
        return try #require(reply["data"])
    }
}

private extension PersonalWorkspace {
    // Script only the model decision and the user's allow/deny choice. Use the
    // live turn directory, approval fingerprint, receipt and final dispatch.
    func agent(_ entry: String, _ op: String?, _ args: [String: CJ], question: String,
               review: String? = nil, allow: Bool = true) async throws -> CJ {
        let connector = try await binding(.connector, entry)
        let chat = Chat(title: "Synthetic", role: .area, areaID: area)
        try await service.store.update { state in
            state.app.chats.append(chat)
            state.revise()
        }
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        let skill = try #require(await latest().bindings?.first { $0.kind == .skill && $0.component == connector.component })
        selection.skill = skill.id
        if op != nil { selection.approved = [connector.id] }
        let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, componentTimeZone: "UTC")
        _ = try await service.message(in: chat.id, input: input, deviceID: user)
        var claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        func session(_ active: ClaimedReply, recovering: Bool) async throws -> TurnSession {
            let state = await latest()
            let pin = try #require(state.context.requests[task])
            let base = try ChatContextPreparation.prepare(work: active.run, model: model, snapshot: state)
            return try await TurnSession(pin, latest: latest, work: active.run, model: model, registry: registry,
                base: base, recovering: recovering, componentStore: service.store, componentHost: service.host, delivery: delivery)
        }
        var turn = try await session(claim, recovering: false)
        func complete(_ plan: ContextPlan, claim: ClaimedReply) async throws {
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            let answer = try await models.invoke(policy)
            try await service.store.update { state in
                try state.completeReply(policy.claim, model: model, result: answer, trace: plan.trace)
            }
        }
        let guidance = try #require(turn.items.first { $0.kind == .skill && $0.source.id == skill.id })
        guard let op else {
            #expect(turn.catalog.operations.isEmpty)
            try await complete(turn.plan(.reply, model: model), claim: claim)
            return .string(guidance.text)
        }
        let prompt = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(turn.catalog.operations.allSatisfy { $0.binding.id == connector.id })
        let operation = try #require(turn.catalog.operations.first { $0.binding.id == connector.id && $0.id == op })
        let range = try #require(prompt.range(of: operation.handle + "-[0-9A-Fa-f]{8}", options: .regularExpression))
        let action: CJ = .object(["op": .string("invoke_operation"), "handle": .string(String(prompt[range])),
                                  "input": .object(args)])
        let command = String(decoding: try JSONEncoder().encode(CJ.object(["requests": .array([action])])), as: UTF8.self)
        if let review {
            let prior = await latest().components.datasets.mapValues(\.revision)
            await #expect(throws: ApprovalWait.self) { try await turn.evaluate(command, latest: latest) }
            #expect(await latest().components.datasets.mapValues(\.revision) == prior)
            let details = try await service.operationDetails(task, device: user)
            let row = try #require(details.componentReview)
            try #require(row["review"]?["operation"] == .string(review))
            let decision = OperationDecision(id: try row.identifier("operationID"), fingerprint: try row.field("digest"),
                sequence: try #require(details.sequence), approve: allow)
            try await decideFromPeer(service, task: task, proposal: details, decision: decision, origin: user, peer: peer)
            if !allow {
                #expect(await latest().components.datasets.mapValues(\.revision) == prior)
                return .null
            }
            claim = try #require(try await service.store.claimQueuedReply())
            try #require(claim.run.id == task)
            turn = try await session(claim, recovering: true)
            try await turn.continueActions(latest: latest)
            #expect(await latest().components.receipts[decision.id]?["status"] == .string("ok"))
            await #expect(throws: (any Error).self) { try await service.decide(task, input: decision, device: user) }
        } else {
            let observed = try await turn.evaluate(command, latest: latest)
            try #require(observed.verified == 1)
        }
        let result = try #require(turn.items.last { $0.source.id == connector.id && $0.kind == .reference })
        let evidence = try JSONDecoder().decode(CJ.self, from: Data(result.text.utf8))
        try await complete(turn.plan(.reply, model: model), claim: claim)
        return evidence
    }
}

@Suite(.serialized, .enabled(if: archivePath != nil))
struct PersonalWorkflowTests {
    @Test func selectedExcerptTranslationAndReviewedJournal() async throws {
        try await PersonalWorkspace.run { f, root, _ in
            let source = try await f.agent("rss", "find", ["query": .string("First")],
                question: "Find feed titles in RSS matching First?", review: "find")
            try #require(source["source"] == .string(feedURL))
            try #require(source["items"]?.list.count == 1)
            let row = try #require(source["items"]?.list.first)
            #expect(row["title"] == .string("First") && row["summary"] == nil && source["text"] == nil)
            let selection = ["id": try #require(row["id"]), "version": try #require(row["version"])]
            let article = try await f.agent("rss", "extract", selection,
                question: "Read a selected excerpt from the RSS feed article First?", review: "extract")
            #expect(article["items"]?.list == [row] && article["source"] == source["source"])
            let text = try article.field("text")
            let link = try row.field("link")
            try #require(text == "Selected paragraph" && link == "https://origin.test/post")
            let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
            #expect(calls.split(separator: "\n").allSatisfy { $0.hasPrefix("/feed ") })

            // Translation is a user-initiated page action, never an Agent tool.
            let guide = try await f.agent("translation", nil, [:], question: "How do I translate selected RSS text?")
            #expect(guide.text.contains("Translator") && guide.text.contains("RSS"))
            let page = try await f.binding(.view, "translate")
            let request: [String: CJ] = ["text": .string("Unselected private line\n" + text),
                "selection": .array([.string("t1")]), "model": .id(f.translator.id), "destination": .string("local"),
                "source": .string("en"), "target": .string("zh-Hans"), "tone": .string("neutral"),
                "maxOutputTokens": .int(1024),
                "glossary": .array([.object(["source": .string(text), "target": .string("选中段落")])])]
            _ = try await f.page(page, "translate-text", request, allow: false)
            let result = try await f.page(page, "translate-text", request, allow: true)
            try #require(result["items"]?.list.count == 1)
            let segment = try #require(result["items"]?.list.first)
            try #require(segment["id"] == .string("t1") && segment["status"] == .string("ok"))
            let translated = try segment.field("text")
            try #require(translated == "选中段落")
            let body = translated + "\n" + link
            let journal = try await f.binding(.view, "journal")
            let proposal: [String: CJ] = ["title": .string(try row.field("title")), "daysFromToday": .int(0),
                "body": .string(body), "id": .id(UUID())]
            for approved in [false, true] {
                let receipt = try await f.agent("journal", "prepare", proposal,
                    question: "Record a journal entry today with this selected translation and source: " + body,
                    review: "append", allow: approved)
                if approved { #expect(receipt["changed"] == .int(1)) }
                let records = try await f.page(journal, "list", ["filter": .object(["status": .string("entry")]),
                    "limit": .int(20)], source: "entries", device: f.peer)
                #expect(records["items"]?.list.count == (approved ? 1 : 0))
                if approved { #expect(records["items"]?.list.first?["body"] == .string(body)) }
            }
            #expect(try String(contentsOf: root.appending(path: "calls"), encoding: .utf8) == calls)
        }
    }
}

private extension PersonalWorkspace {
    func dailyHabit(reminders: Bool = false) async throws -> String {
        // Keep both sides of the test away from the calendar-day rollover.
        let clock = Date.now.timeIntervalSince1970
        let late = Int(clock) % 86400 > 22 * 3600
        let zone = late ? "Asia/Tokyo" : "UTC"
        let day = Date(timeIntervalSince1970: clock + (late ? 9 * 3600 : 0) - 86400)
        let yesterday = String(day.ISO8601Format().prefix(10))
        let overview = try await agent("habits", "overview", ["section": .string("plans")],
            question: "Review habits and streaks?")
        try #require(overview["items"]?.list.isEmpty == true)
        let create: [String: CJ] = ["revision": try #require(overview["revision"]), "action": .string("create"),
            "id": .string("read"), "title": .string("Read"), "start": .string(yesterday), "mode": .string("count"),
            "unit": .string("pages"), "target": .int(3), "zone": .string(zone),
            "remind": .bool(reminders), "time": .string("12:00")]
        let receipt = try await agent("habits", "prepare", create,
            question: "Prepare a habit change to read three pages daily from yesterday?", review: "save")
        #expect(receipt["changed"] == .int(reminders ? 15 : 1))
        return yesterday
    }
}

extension PersonalWorkflowTests {
    @Test func offlineBackfillAndMidnightAccounting() async throws {
        try await PersonalWorkspace.run { f, root, site in
            stopLoopbackServer(site)
            try #require(!site.isRunning)
            try #require(await f.latest().app.models.allSatisfy { $0.kind == .mock })
            let reader = try await f.binding(.view, "reader")
            let offline = try await f.page(reader, "timeline", [:], allow: true)
            #expect(offline["status"] == .string("unavailable") && offline["stale"] == .bool(true))
            let yesterday = try await f.dailyHabit()
            let filter: [String: CJ] = ["section": .string("history"), "id": .string("read"), "date": .string(yesterday)]
            let prior = try await f.agent("habits", "overview", filter, question: "Review habits for yesterday?")
            #expect(prior["items"]?.list.first?["count"] == .int(0))
            let receipt = try await f.agent("habits", "prepare",
                ["revision": try #require(prior["revision"]), "action": .string("check"), "id": .string("read"),
                 "date": .string(yesterday)], question: "Prepare a habit change to check in for yesterday?", review: "save")
            #expect(receipt["changed"] == .int(1))
            let updated = try await f.agent("habits", "overview", filter, question: "Review habits for yesterday?")
            #expect(updated["items"]?.list.first?["count"] == .int(3))
            #expect(updated["items"]?.list.first?["dayKey"] == .string("read." + yesterday))
            let page = try await f.binding(.view, "habits")
            let visible = try await f.page(page, "overview", ["section": .string("plans")], source: "plans", device: f.peer)
            #expect(visible["revision"] == updated["revision"])
            let plan = try #require(visible["items"]?.list.first)
            #expect(plan["count"] == .int(0) && plan["streak"] == .int(1) && plan["remaining"] == .int(3))

            let current = try await f.agent("tracker", "current", [:], question: "Current timer and elapsed time?")
            try #require(current["status"] == .string("idle"))
            let booking: [String: CJ] = ["action": .string("manual"), "revision": try #require(current["revision"]),
                "operationId": .id(UUID()), "project": .string("Reading"), "timeZone": .string("UTC"),
                "start": .string("2026-01-01T23:50:00Z"), "end": .string("2026-01-02T00:10:00Z"),
                "breaks": .string("2026-01-01T23:55:00Z / 2026-01-02T00:05:00Z")]
            let preflight = try await f.agent("tracker", "check", booking, question: "Check a time entry for overlap?")
            try #require(preflight["overlap"] == .bool(false) && preflight["seconds"] == .int(600))
            let committed = try await f.agent("tracker", "prepare", booking,
                question: "Review timer change for midnight reading?", review: "commit")
            #expect(committed["changed"] == .int(1))
            let tracker = try await f.binding(.view, "tracker")
            let stored = try await f.page(tracker, "lookup", ["ids": .array([try #require(booking["operationId"])])],
                                          device: f.peer)
            #expect(stored["items"]?.list.first?["lastOperation"] == booking["operationId"])
            for period in ["week", "month"] {
                let args: [String: CJ] = ["period": .string(period), "date": .string("2026-01-01"), "timeZone": .string("UTC")]
                let report = try await f.agent("tracker", "report", args, question: "Weekly or monthly time report?")
                #expect(report["seconds"] == .int(600) && report["overlapSeconds"] == .int(0))
                #expect(report["items"]?.list.map { $0["day"]?.text } == ["2026-01-01", "2026-01-02"])
                #expect(report["items"]?.list.map { $0["seconds"]?.intValue } == [300, 300])
                let copy = try await f.page(tracker, "report", args, device: f.peer)
                #expect(copy["items"] == report["items"])
            }
            // A local page can also write with zero configured models.
            try await f.service.store.update { state in
                state.app.models = []
                state.revise()
            }
            let journal = try await f.binding(.view, "journal")
            let note: CJ = .object(["id": .id(UUID()), "date": .string(yesterday), "time": .string("21:00"),
                "title": .string("Reading"), "status": .string("entry"), "body": .string("Offline note"),
                "tags": .string(""), "timeZone": .string("UTC")])
            let added = try await f.page(journal, "add", ["revision": .int(0), "records": .array([note])], allow: true)
            #expect(added["changed"] == .int(1))
            let records = try await f.page(journal, "list", ["filter": .object(["status": .string("entry")]),
                "limit": .int(1)], source: "entries", device: f.peer)
            #expect(records["items"]?.list.first?["body"] == note["body"])
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "calls").path))
        }
    }
}

extension PersonalWorkflowTests {
    @Test func pausedAreaMigrationStopsScheduledRefreshAndDatedReminders() async throws {
        try await PersonalWorkspace.run { f, root, _ in
            let habits = try await f.binding(.connector, "habits")
            let rss = try await f.binding(.connector, "rss")
            try await f.manage("automate", ["binding": .id(habits.id), "name": .string("Private reminder"),
                "operation": .string("records"), "trigger": .string("record"), "notice": .string("due"),
                "target": .id(f.user), "timeZone": .string("UTC"), "time": .string("12:00"), "preview": .bool(false),
                "budget": .int(10), "input": .object([:])])
            _ = try await f.dailyHabit(reminders: true)
            try await f.manage("automate", ["binding": .id(rss.id), "name": .string("Read"),
                "operation": .string("refresh"), "trigger": .string("schedule"), "network": .bool(true),
                "timeZone": .string("UTC"), "schedule": .string("12:00"), "budget": .int(10),
                "input": .object(["resource": .string(feedURL)])])
            let state = await f.latest()
            let workspace = try #require(state.workspaceID)
            let rules = try state.components.rules.values.map(state.automation)
            let refresh = try #require(rules.first { $0.binding == rss.id })
            let notice = try #require(rules.first { $0.binding == habits.id })
            let calls = root.appending(path: "calls")
            func tick(_ seconds: Int) async throws {
                try await f.service.automationTick(gateway: f.models, now: Date(timeIntervalSince1970: Double(seconds)),
                                                   delivery: f.delivery)
            }
            func poll(_ seconds: Int) async throws -> CJ {
                try await f.service.store.update { state in
                    try state.notices(.object(["action": .string("notices"), "workspace": .id(workspace)]),
                                      device: f.user, now: seconds)
                }
            }
            // Simulate scheduled dispatch at the next two due instants, without
            // changing wall time or contacting the OS notification service.
            try await tick(Int(Date.now.timeIntervalSince1970))
            let initial = await f.latest()
            let reminders = try initial.automation(#require(initial.components.rules[notice.id]))
            let first = try #require(reminders.notification?.next)
            let morning = try #require(refresh.next)
            for point in Set([first, morning]).sorted() {
                try await tick(point)
                if point == first {
                    let delivered = try await poll(point)
                    #expect(delivered["items"]?.list.count == 1)
                    #expect(delivered["items"]?.list.first?["title"] == .string(""))
                    #expect(try await poll(point)["items"]?.list.isEmpty == true)
                }
            }
            let before = await f.latest()
            let updated = try before.automation(#require(before.components.rules[refresh.id]))
            try #require(updated.status == .completed)
            try #require(updated.result?["items"]?.list.count == 2)
            let readings = try String(contentsOf: calls, encoding: .utf8)
            #expect(readings == "/feed \n")
            try await f.service.store.update { [area = f.area] state in
                try state.disablePausedRules(in: area, installations: nil, now: .now)
                try state.recoverAutomations()
            }
            let next = max(first, morning) + 86400
            try await tick(next)
            let stopped = try await poll(next)
            #expect(stopped["items"]?.list.isEmpty == true && stopped["active"]?.list.isEmpty == true)
            await #expect(throws: (any Error).self) {
                try await f.service.triggerAutomation(.object(["action": .string("runRule"), "requestID": .id(UUID()),
                    "rule": .id(refresh.id)]), device: f.user)
            }
            let after = await f.latest()
            #expect(try String(contentsOf: calls, encoding: .utf8) == readings)
            #expect(after.components.sync?[refresh.id] == nil)
            for id in [notice.id, refresh.id] {
                let old = try before.automation(#require(before.components.rules[id]))
                let current = try after.automation(#require(after.components.rules[id]))
                #expect(!current.enabled && current.status == .paused && current.spent == old.spent && current.pending.isEmpty)
                #expect(current.result == nil && current.notification?.items.isEmpty != false)
            }
            #expect(before.components.datasets.mapValues(\.revision) == after.components.datasets.mapValues(\.revision))
        }
    }
}
#endif
