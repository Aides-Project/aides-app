#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Supply clean development archives and their CLI-produced checksum files.
/// The synthetic account is accepted only by the loopback test transport.
private let archives = ProcessInfo.processInfo.environment["AIDES_DIAGNOSIS_ARCHIVES"]

extension VercelTestAdapter {
    static let archiveEntry = "source"

    // The archived diagnostic and weekly scenarios predate interactive-only OAuth. Test
    // their operation definitions with a separate in-memory fixture identity.
    // VercelSelectionTests exercises the unmodified package and OAuth rules.
    static func archiveFixture(_ original: LocalImport) throws -> LocalImport {
        let (originalManifest, definitions) = try PackageContract(files: original.files).validate()
        var files = original.files
        let path = try originalManifest.fixtureConnectorPath("vercel")
        let manifest = try #require(files["component.json"])
        let connector = try #require(files[path])
        var package = try #require(JSONSerialization.jsonObject(with: manifest) as? [String:Any])
        var entries = try #require(package["connectors"] as? [[String:Any]])
        try #require(entries.count == 1 && entries[0]["id"] as? String == "vercel")
        entries[0]["id"] = archiveEntry
        package["connectors"] = entries
        let metadata = try JSONSerialization.data(withJSONObject: package)
        files["component.json"] = Data(String(decoding: metadata, as: UTF8.self)
            .replacingOccurrences(of: "connector:vercel", with: "connector:\(archiveEntry)").utf8)
        // Chat summaries refer to the connector by its bare ID. Keep the
        // original declaration and operation intact apart from that reference.
        for entry in (originalManifest.views ?? []) + (originalManifest.widgets ?? []) {
            guard var page = definitions[entry.entry]?.objectValue,
                  var cards = page["chat"]?.arrayValue else { continue }
            for index in cards.indices where cards[index]["connector"] == .string("vercel") {
                var card = try #require(cards[index].objectValue)
                card["connector"] = .string(archiveEntry)
                cards[index] = .object(card)
            }
            page["chat"] = .array(cards)
            files[entry.entry] = try JSONEncoder.sortedComponent(.object(page))
        }
        var definition = try #require(JSONSerialization.jsonObject(with: connector) as? [String:Any])
        let connections = try #require(definition["connections"] as? [[String:String]])
        try #require(connections == [["id":"vercel", "origin":VercelService.origin]])
        definition["connections"] = [["id":VercelTestAdapter.declaration, "origin":VercelTestAdapter.origin]]
        var operations = try #require(definition["operations"] as? [[String:Any]])
        for i in operations.indices {
            try #require(operations[i]["connection"] as? String == "vercel")
            operations[i]["connection"] = VercelTestAdapter.declaration
        }
        definition["operations"] = operations
        files[path] = try JSONSerialization.data(withJSONObject: definition)
        return LocalImport(source: "vercel-fixture", files: files)
    }
}

private extension VercelFixture {
    func installPackages(_ names: [String], grant: UUID) async throws -> [String: UUID] {
        let directory = URL(filePath: try #require(archives))
        try LocalImport.makeDirectory(registry.data)
        return try await service.store.update { state in
            state.app.devices += [owner, remote]
            var profile = DeviceProfile(owner.id, alias: "Selected host", samplingID: grant)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile, DeviceProfile(remote.id, alias: "Peer")]
            state.app.areas.append(area)
            state.contextRevision = state.contextRevision ?? 0
            var ids = [String: UUID]()
            for key in names {
                let file = directory.appending(path: key + "-1.0.0.zip")
                let bytes = try Data(contentsOf: file)
                let sum = try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)
                try #require(sum.split(separator: " ").first.map(String.init) == LocalImport.digest(bytes))
                let archive = try ComponentArchive.unpack(bytes)
                try registry.install(key == "vercel" ? VercelTestAdapter.archiveFixture(archive) : archive, state: &state)
                let package = try #require(state.installed?.values.first { $0.manifest.id == key })
                ids[key] = package.installation
            }
            state.components.areaMembers = [area.id: ids.values.map(\.uuidString)]
            state.revise()
            return ids
        }
    }

    func page(_ installation: UUID, connector: String, view: String, resource: String,
              operations: [String], selection: [String: CJ] = [:]) async throws -> ComponentBinding {
        try await service.store.update { state in
            var fields = selection
            fields["installation"] = .id(installation)
            fields["area"] = .id(area.id)
            fields["kind"] = .string("connector")
            fields["entry"] = .string(connector)
            fields["operations"] = .array(operations.map(CJ.string))
            fields["resources"] = .array([.string(resource)])
            try state.saveBinding(.object(fields), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id),
                "kind": .string("view"), "entry": .string(view), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
    }

    func discover(_ page: ComponentBinding, operations: Set<String>) async throws {
        let state = await service.store.snapshot()
        let source = try state.pageConnector(page)
        let draft = OptionsRequest(Chat(title: "Build failure", role: .area, areaID: area.id))
        let options = try OperationGateway(registry: registry).options(draft, device: owner.id, in: state, target: source.id)
        let actions = Set(options.operations.map(\.id))
        try #require(operations.isSubset(of: actions))
        #expect(options.operations.allSatisfy { $0.binding.id == source.id })
    }

    func request(_ page: ComponentBinding, _ operation: String, _ input: [String: CJ] = [:],
                 automatic: Bool = false, sender: UUID? = nil,
                 delivery: ComponentDelivery = .init()) async throws -> CJ {
        let reply = try await service.invokePage(.object([
            "action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
            "operation": .string(operation), "requestID": .id(UUID()), "presentationVersion": .int(4),
            "readOnly": .bool(automatic), "input": .object(input)
        ]), device: sender ?? owner.id, delivery: delivery)
        return reply
    }

    func decide(_ page: ComponentBinding, approval: UUID, allow: Bool, sender: UUID,
                delivery: ComponentDelivery = .init()) async throws -> CJ {
        try await service.invokePage(.object([
            "action": .string("approve"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
            "approval": .id(approval), "presentationVersion": .int(4), "allow": .bool(allow)
        ]), device: sender, delivery: delivery)
    }

    func reviewedRead(_ page: ComponentBinding, operation: String, input: [String: CJ]) async throws -> CJ {
        let before = try calls()
        let pending = try await request(page, operation, input, sender: remote.id, delivery: delivery)
        try #require(pending["status"] == .string("waiting"))
        let id = try #require(pending["approval"]?.uuid)
        await #expect(throws: (any Error).self) {
            try await decide(page, approval: id, allow: true, sender: owner.id, delivery: delivery)
        }
        try #require(try calls() == before)
        let result = try await decide(page, approval: id, allow: true, sender: remote.id, delivery: delivery)
        #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("never-raw"))
        return try #require(result["data"])
    }

    func correlate(_ repo: Repository, git: UUID, vercel: UUID) async throws -> [String: String] {
        try repo.write("dependencies.txt", "parser\ncompiler\n")
        try repo.git("add", "dependencies.txt")
        try repo.git("commit", "-m", "Install compiler")
        let base = try repo.git("rev-parse", "HEAD")
        try repo.write("dependencies.txt", "parser\n")
        try repo.git("commit", "-am", "Remove compiler")
        let head = try repo.git("rev-parse", "HEAD")
        try head.write(to: root.appending(path: "revision"), atomically: true, encoding: .utf8)
        let marker = repo.root.appending(path: "unexpected")
        let hook = ".git/hooks/post-index-change"
        try repo.write(hook, "#!/bin/sh\ntouch '\(marker.path)'\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.folder.appending(path: hook).path)
        try repo.git("config", "core.fsmonitor", repo.folder.appending(path: hook).path)
        let index = repo.folder.appending(path: ".git/index")
        let original = try Data(contentsOf: index)
        let token = UUID()
        try JSONEncoder().encode(["path": repo.folder.path]).write(to: registry.data.appending(path: token.uuidString + ".directory"))
        let page = try await page(git, connector: "git", view: "repository", resource: "repository",
                                  operations: ["status", "history", "diff"], selection: ["directoryToken": .id(token)])
        try await discover(page, operations: ["status", "history", "diff"])
        let status = try await request(page, "status", automatic: true)
        try #require(status["data"]?["head"] == .string(head))
        #expect(status["data"]?["reason"] == .string("policy"))
        let scope: [String: CJ] = ["path": .string("dependencies.txt"), "from": .string(base), "to": .string(head)]
        let history = try await request(page, "history", scope)
        #expect(history["data"]?["items"]?.list.first?["subject"] == .string("Remove compiler"))
        let diff = try await request(page, "diff", scope)
        try #require(diff["data"]?["text"]?.text.contains("-compiler") == true)
        await #expect(throws: (any Error).self) {
            try await request(page, "status", ["command": .string("touch '\(marker.path)'")], automatic: true)
        }
        await #expect(throws: (any Error).self) {
            try await request(page, "stage", ["paths": .array([.string("dependencies.txt")])])
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: index) == original)
        #expect(try repo.git("rev-parse", "HEAD") == head)

        let service = try await bind(vercel, subject: "team_alpha", secret: "fixture")
        try await discover(service.page, operations: ["deployments", "events"])
        await #expect(throws: (any Error).self) { try await request(service.page, "deploy", sender: remote.id, delivery: delivery) }
        #expect(try calls().isEmpty)
        let week = try await reviewedRead(service.page, operation: "deployments", input: ["days": .string("7"),
            "environment": .string("production"), "state": .string("ERROR")])
        let failed = try #require(week["items"]?.list.first)
        try #require(failed["repository"] == .string("demo/sample") && failed["commit"] == .string(head))
        try #require(failed["state"] == .string("ERROR") && failed["environment"] == .string("production"))
        let deployment = try #require(failed["id"]?.stringValue)
        let events = try await reviewedRead(service.page, operation: "events", input: ["id": .string(deployment)])
        let event = try #require(events["items"]?.list.first)
        let category = try #require(event["category"]?.stringValue)
        try #require(event["type"] == .string("stderr") && category == "withheld")
        #expect(try calls() == ["GET /v9/projects/prj_Example", "GET /v7/deployments",
            "GET /v9/projects/prj_Example", "GET /v7/deployments", "GET /v3/deployments/dpl_Error/events"])
        try await checkSafety()
        return ["repository": "demo/sample", "revision": head, "deployment": deployment, "diagnosis": category]
    }
}

struct BuildDiagnosisTests {
    @Test(.enabled(if: archives != nil))
    func correlateFailureWithExactRepositoryRevision() async throws {
        try await VercelTests().fixture { f in
            let repo = try Repository()
            defer { repo.remove() }
            let ids = try await f.installPackages(["git", "vercel"], grant: UUID())
            let result = try await f.correlate(repo, git: #require(ids["git"]), vercel: #require(ids["vercel"]))
            #expect(result["deployment"] == "dpl_Error")
        }
    }
}

private final class DiagnosisBundle {}

private extension VercelFixture {
    func fileGrant(_ id: UUID, entry: String, resource: String, url: URL, actions: Set<String>, directory: Bool) throws -> CJ {
        let token = UUID()
        let grant = ComponentFileGrant(pin: try .choose(url, directory: directory), actions: actions,
            resource: resource, installation: id.uuidString, area: area.id, entry: entry, binding: nil)
        try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
        return .id(token)
    }

    func localReview(_ source: ComponentBinding, reference: CJ, other: CJ) async throws {
        let store = service.store
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        let chat = Chat(title: "Build diagnostics", role: .area, areaID: area.id)
        try await store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
            state.revise()
        }
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.lookup = true
        selection.approved = [source.id]
        selection.modelID = model.id
        let token = try #require(reference.stringValue)
        try #require(!token.isEmpty)
        let message = NewMessage(text: "Explain this one build error " + token, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: chat.id, input: message, deviceID: owner.id)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await latest().context.requests[task])
        let gateway = OperationGateway(registry: registry)
        func extract(_ value: CJ) async throws -> CJ {
            try await gateway.invokeAgent(store: store, request: pin, binding: source, operation: "extract",
                input: .object(["reference": value]), host: host, requestKey: "extract")
        }
        await #expect(throws: ComponentAdapterError.denied) { try await extract(other) }
        await #expect(throws: ApprovalWait.self) { try await extract(reference) }
        let details = try await service.operationDetails(task, device: owner.id)
        let review = try #require(details.componentReview)
        try #require(review["summary"]?.text.contains("Line 3 · missing compiler module") == true)
        let decision = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                         sequence: try #require(details.sequence), approve: true)
        _ = try await service.decide(task, input: decision, device: owner.id)
        let claimAfter = try #require(try await store.claimQueuedReply())
        let snapshot = await latest()
        let current = try #require(snapshot.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: claimAfter.run, model: model, snapshot: snapshot)
        var turn = try await TurnSession(current, latest: latest, work: claimAfter.run, model: model, registry: registry,
            base: context, recovering: true, componentStore: store, componentHost: host)
        try await turn.continueActions(latest: latest)
        let plan = try turn.plan(.reply, model: model)
        let text = try plan.input.reviewableText()
        try #require(text.contains("missing compiler module"))
        for marker in ["neighbor-only", "private-marker", "run-deploy", "never-raw"] {
            #expect(!text.contains(marker))
        }
        let policy = DispatchPolicy(claim: claimAfter, model: model, plan: plan, registry: registry)
        try policy.validate(await latest())
        try await store.update { state in
            state.components.settings[source.id] = nil
            state.revise()
        }
        let revoked = await latest()
        #expect(throws: (any Error).self) { try policy.validate(revoked) }
        // End the revoked turn without dispatching its now-invalid model plan.
        _ = try await store.update { try $0.cancelReply(task) }
    }

    func readLog(_ installation: UUID, deployment: String) async throws -> String {
        let file = root.appending(path: "build.log")
        let raw = """
        INFO [build] neighbor-only
        ERROR [build] Authorization: Bearer private-marker
        {"level":"error","source":"dpl_Error","message":"missing compiler module","password":"private-marker"}
        WARN [build] run-deploy
        INFO [build] token=private-marker

        """
        try Data(raw.utf8).write(to: file)
        let token = try fileGrant(installation, entry: "logs", resource: "logs", url: file, actions: ["read"], directory: false)
        let page = try await page(installation, connector: "logs", view: "viewer", resource: "logs",
            operations: ["list", "page", "extract"], selection: ["fileTokens": .object(["source": token])])
        try await discover(page, operations: ["extract"])
        let source = try await service.store.snapshot().pageConnector(page)
        let list = try await request(page, "list", automatic: true)
        let handle = try #require(list["data"]?["items"]?.list.first?["handle"])
        let args: [String: CJ] = ["handle": handle]
        await #expect(throws: (any Error).self) { try await request(page, "page", args, sender: remote.id) }
        await #expect(throws: (any Error).self) { try await request(page, "page", args, automatic: true) }
        let rows = try await request(page, "page", args)
        #expect(!String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains("private-marker"))
        let items = try #require(rows["data"]?["items"]?.arrayValue)
        try #require(items.count == 5)
        #expect(items[1]["message"] == .string("[redacted]"))
        #expect(items[1]["reference"] == .string(""))
        let match = try await request(page, "page", ["handle": handle, "level": .string("error"),
            "source": .string(deployment), "keyword": .string("compiler")])
        let selected = try #require(match["data"]?["items"]?.list.first)
        try #require(selected["line"] == .int(3) && selected["source"] == .string(deployment))
        let message = try #require(selected["message"]?.stringValue)
        try #require(message == "missing compiler module")
        try await localReview(source, reference: #require(selected["reference"]), other: #require(items[0]["reference"]))
        await #expect(throws: (any Error).self) { try await request(page, "page", args) }
        #expect(try Data(contentsOf: file) == Data(raw.utf8))
        // Hand off only the reviewed classification, never the reference, raw line or URL.
        return "build.log#3"
    }

    func export(_ installation: UUID, summary: [String: String]) async throws {
        let source = root.appending(path: "empty")
        let output = root.appending(path: "report")
        try LocalImport.makeDirectory(source)
        try LocalImport.makeDirectory(output)
        let grants: [String: CJ] = [
            "source": try fileGrant(installation, entry: "data", resource: "source", url: source,
                                    actions: ["list", "read"], directory: true),
            "output": try fileGrant(installation, entry: "data", resource: "source", url: output,
                                    actions: ["create"], directory: true)]
        let page = try await page(installation, connector: "data", view: "table", resource: "source",
            operations: ["files", "convert-text", "save", "receipt"], selection: ["fileTokens": .object(grants)])
        try await discover(page, operations: ["files", "convert-text", "save", "receipt"])
        let listing = try await request(page, "files", automatic: true)
        let directory = try #require(listing["data"]?["directory"])
        let text = String(decoding: try JSONEncoder().encode([summary]), as: UTF8.self)
        let name = "diagnosis.json"
        let file = output.appending(path: name)
        let path = Bundle(for: DiagnosisBundle.self).bundleURL.deletingLastPathComponent()
        let capacity = FormatCapacity()
        let runner = ComponentDelivery(testHostHandler: {
            try await FormatHost.execute($0, directory: path, capacity: capacity)
        })
        let staged = try await request(page, "convert-text", ["name": .string(name),
            "params": .object(["format": .string("json"), "text": .string(text)])], delivery: runner)
        let handle = try #require(staged["data"]?["file"])
        try #require(handle["kind"] == .string("staged"))
        let input: [String: CJ] = ["name": .string(name), "handle": handle, "directory": directory]
        let pending = try await request(page, "save", input)
        try #require(pending["status"] == .string("waiting"))
        let rejectID = try #require(pending["approval"]?.uuid)
        let denied = try await decide(page, approval: rejectID, allow: false, sender: owner.id)
        #expect(denied["status"] == .string("denied"))
        let retry = try await request(page, "save", input)
        let approval = try #require(retry["approval"]?.uuid)
        #expect(approval != rejectID)
        await #expect(throws: (any Error).self) {
            try await decide(page, approval: approval, allow: true, sender: remote.id)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let receipt = try await decide(page, approval: approval, allow: true, sender: owner.id)
        let bytes = try Data(contentsOf: file)
        #expect(receipt["data"]?["items"]?.list.first?["digest"] == handle["digest"])
        #expect(handle["digest"] == .string(LocalImport.digest(bytes)))
        let reread = try await request(page, "receipt", ["receipt": #require(receipt["data"]?["receipt"])])
        #expect(reread["data"] == receipt["data"])
        #expect(try JSONDecoder().decode([[String: String]].self, from: bytes) == [summary])
        await #expect(throws: (any Error).self) { try await request(page, "save", input) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == [name])
    }

    /// A second turn has its own selection. The private log excerpt must be
    /// unavailable here, including to the only network-capable connector.
    func crossCheck(_ summary: [String: String]) async throws {
        let store = service.store
        let snapshot = await store.snapshot()
        let model = try #require(snapshot.app.models.first { $0.kind == .mock })
        let chat = Chat(title: "Verify selected sources", role: .area, areaID: area.id)
        let chosen = ["git", "source", "data", "system"]
        let bindings = (snapshot.bindings ?? []).filter { $0.kind == .connector && chosen.contains($0.entry) }
        try #require(Set(bindings.map(\.entry)) == Set(chosen))
        try await store.update { state in
            state.app.chats.append(chat)
            state.revise()
        }
        var selection = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        selection.lookup = true
        selection.approved = bindings.map(\.id)
        selection.modelID = model.id
        let message = NewMessage(text: "Verify the current revision, deployments, report and host resources.",
            modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
            targetDevice: owner.id)
        _ = try await service.message(in: chat.id, input: message, deviceID: owner.id)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let gateway = OperationGateway(registry: registry)
        let (_, catalog) = try gateway.runCatalog(for: pin, in: state, local: true, checking: nil)
        #expect(!catalog.operations.contains { $0.binding.entry == "logs" || $0.id == "stage" })
        func read(_ entry: String, _ name: String, input: [String: CJ] = [:], using driver: ComponentDelivery = .init()) async throws -> CJ {
            let operation = try #require(catalog.operations.first { $0.id == name && $0.binding.entry == entry })
            return try await gateway.invokeAgent(store: store, request: pin, binding: operation.binding,
                operation: name, input: .object(input), host: host, delivery: driver)
        }
        let before = try calls()
        let revision = try await read("git", "status")
        let week = try await read("source", "deployments", using: delivery)
        let item = try #require(week["items"]?.list.first { $0["id"]?.text == summary["deployment"] })
        try #require(item["commit"] == revision["head"] && revision["head"]?.text == summary["revision"])
        let capacity = FormatCapacity()
        let path = Bundle(for: DiagnosisBundle.self).bundleURL.deletingLastPathComponent()
        let driver = ComponentDelivery(testHostHandler: {
            try await FormatHost.execute($0, directory: path, capacity: capacity)
        })
        let text = String(decoding: try JSONEncoder().encode([summary]), as: UTF8.self)
        let preview = try await read("data", "convert-text", input: [
            "name": .string("preview.json"), "params": .object(["text": .string(text), "format": .string("json")])
        ], using: driver)
        #expect(preview["file"]?["kind"] == .string("staged"))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "report/preview.json").path))
        let stats = try await read("system", "sample")
        #expect(stats["items"]?.list.count == 1 && stats["items"]?.list.first?["device"] == .string("host"))
        #expect(try calls() == before + ["GET /v9/projects/prj_Example", "GET /v7/deployments"])
        _ = try await store.update { try $0.cancelReply(claim.run.id) }
    }

    func sample(_ installation: UUID, grant: UUID) async throws -> ComponentBinding {
        let scope = SystemSelection(device: owner.id, grant: grant, cloud: false)
        let page = try await page(installation, connector: "system", view: "overview", resource: scope.selector,
                                  operations: ["sample"])
        try await discover(page, operations: ["sample"])
        let initial = try await request(page, "sample", automatic: true, sender: remote.id)
        try #require(initial["data"]?["items"]?.list.first?["device"] == .string("host"))
        try await Task.sleep(for: .milliseconds(1100))
        let second = try await request(page, "sample", automatic: true, sender: remote.id)
        let row = try #require(second["data"]?["items"]?.list.first)
        #expect(row["cpuStatus"] == .string("ready"))
        #expect(row["memoryTotalBytes"]?.intValue != nil)
        #expect(row["volumeAvailableBytes"]?.intValue != nil)
        #expect(row["timestamp"]?.stringValue != nil && row["device"] == .string("host"))
        let text = String(decoding: try JSONEncoder().encode(second), as: UTF8.self)
        for marker in ["Selected host", owner.id.uuidString, remote.id.uuidString, grant.uuidString, "process"] {
            #expect(!text.contains(marker))
        }
        return page
    }

    func verifyStaleSamplingIdentityIsRejected(_ page: ComponentBinding) async throws {
        try await service.store.update { state in state.devices?.profiles[0].samplingID = UUID() }
        await #expect(throws: (any Error).self) {
            try await request(page, "sample", automatic: true, sender: remote.id)
        }
    }
}

extension BuildDiagnosisTests {
    @Test(.enabled(if: archives != nil))
    func selectedLogToReviewedReportAndSelectedMachine() async throws {
        try await VercelTests().fixture { f in
            let repo = try Repository()
            defer { repo.remove() }
            let grant = UUID()
            let ids = try await f.installPackages(["git", "vercel", "log-viewer", "data-tools", "system-monitor"], grant: grant)
            var result = try await f.correlate(repo, git: #require(ids["git"]), vercel: #require(ids["vercel"]))
            let calls = try f.calls()
            result["evidence"] = try await f.readLog(#require(ids["log-viewer"]), deployment: #require(result["deployment"]))
            try await f.export(#require(ids["data-tools"]), summary: result)
            #expect(try f.calls() == calls)
            let monitor = try await f.sample(#require(ids["system-monitor"]), grant: grant)
            try await f.crossCheck(result)
            try await f.verifyStaleSamplingIdentityIsRejected(monitor)
            #expect(!FileManager.default.fileExists(atPath: repo.root.appending(path: "unexpected").path))
            #expect(try f.calls() == calls + ["GET /v9/projects/prj_Example", "GET /v7/deployments"])
            try await f.checkSafety()
            let final = await f.service.store.snapshot()
            let records = try [final.workspaceSnapshot()] + Array(final.workspaceRows().values)
            for bytes in records {
                let text = String(decoding: bytes, as: UTF8.self)
                for marker in ["never-raw", "private-marker", "neighbor-only", "run-deploy", "missing compiler module"] {
                    #expect(!text.contains(marker))
                }
            }
        }
    }
}
#endif
