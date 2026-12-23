import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

/// Run once per process with --no-parallel, AIDES_SCALE_PACKAGES=0, 10, 30 or 38
/// and AIDES_SCALE_MIRROR pointing at the local signed v2 test mirror.
/// All catalog and package requests must finish within that fixture.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SCALE_PACKAGES"] != nil))
struct InstalledScaleTests {
    private let pilots: Set<String> = [
        "calendar", "finance", "github", "library", "terminal", "tasks", "notes", "flashcards", "weather", "reminders"
    ]

    /// Keep only the IDs and paths across a service restart. Holding on to
    /// the installer would retain a second decoded catalog during RSS sampling.
    private struct Workspace {
        let host: AidesServer.Host
        let chat: Chat
        let owner: UUID
        let model: ModelProfile
        let folder: URL
        let root: URL
    }

    private func prepare(_ count: Int, distribution: ComponentDistribution) async throws -> Workspace {
        let fixture = try await OperationFixture()
        do {
            try await install(count, fixture:fixture, distribution:distribution)
            return Workspace(host:fixture.service.host, chat:fixture.chat, owner:fixture.owner,
                model:fixture.model, folder:fixture.folder, root:fixture.root)
        } catch {
            fixture.cleanup()
            throw error
        }
    }

    private func install(_ count: Int, fixture f: OperationFixture, distribution: ComponentDistribution) async throws {
        guard count > 0 else { return }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let area = try #require(f.chat.areaID)
        func manage(_ fields: [String:CJ]) async throws -> CJ {
            try await gateway.manage(.object(fields), device: f.owner, service: f.service, distribution: distribution)
        }
        let query: [String:CJ] = ["action":.string("index"), "hostCapabilities":HostCapability.advertisement]
        let catalog = try await manage(query)
        let names = try #require(catalog["entries"]?.list.compactMap { $0["id"]?.text })
        let selected = count == pilots.count ? pilots : Set(names)
        try #require(selected.isSubset(of: names) && selected.count == count && pilots.isSubset(of: selected))
        for name in selected.sorted() {
            let index = try await manage(query)
            try #require(index["cached"] == .bool(false))
            let entry = try #require(index["entries"]?.list.first { $0["id"] == .string(name) })
            var request: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"),
                "catalogEntry":entry, "hostCapabilities":HostCapability.advertisement]
            for field in ["workspaceID","deviceID","revision","catalogRevision","registryVersion"] {
                request[field] = index[field]
            }
            let result = try await manage(request)
            let state = await f.service.store.snapshot()
            let key = try result.field("installation")
            let item = try #require(state.installed?[key])
            try #require(item.github?.official == true && item.digest == entry["digest"]?.text)
            try #require(item.effectiveUpdatePolicy == "auto")
            try registry.verifyContents(item)
            _ = try await manage(["action":.string("join"), "workspaceID":.id(try #require(state.workspaceID)),
                "revision":.int(state.contextRevision ?? 0), "area":.id(area), "installation":.string(item.storageKey),
                "generation":.id(try #require(item.generation))])
        }
        // Exercise discovery with real grants for local datasets. No account,
        // folder, external service or provider permission is fabricated.
        try await f.service.store.update { state in
            for item in (state.installed ?? [:]).values {
                let id = CJ.string(item.storageKey)
                for entry in item.manifest.connectors ?? [] {
                    let definition = try #require(item.definitions?[entry.entry])
                    guard let schema = definition["datasets"]?.list.first else { continue }
                    let set = try state.editDataset(.object(["action":.string("createDataset"), "installation":id,
                        "area":.id(area), "entry":.string(entry.id), "name":.string("Synthetic"),
                        "schema":.string(try schema.field("id"))]), in:registry)
                    let operations = definition["operations"]?.list.filter {
                        ["storage","javascript"].contains($0["execution"]?["adapter"]?.text ?? "") &&
                            $0["effects"]?.strings.contains("outbound") != true
                    }.compactMap { $0["id"] } ?? []
                    try state.saveBinding(.object(["installation":id, "area":.id(area), "kind":.string("connector"),
                        "entry":.string(entry.id), "dataset":.id(try set.identifier("dataset")),
                        "operations":.array(operations)]), registry:registry)
                    let connector = try #require(state.bindings?.last?.id)
                    for skill in item.manifest.skills ?? [] {
                        try state.saveBinding(.object(["installation":id, "area":.id(area), "kind":.string("skill"),
                            "entry":.string(skill.id), "connector":.id(connector)]), registry:registry)
                    }
                }
            }
            state.revise()
        }
    }

    private func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }

    private func bytes(at url: URL) throws -> Int {
        guard let paths = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var size = 0
        for case let file as URL in paths {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == true { size += values.fileSize ?? 0 }
        }
        return size
    }

    @Test func signedCatalogCost() async throws {
        let env = ProcessInfo.processInfo.environment
        let count = try #require(env["AIDES_SCALE_PACKAGES"].flatMap(Int.init))
        try #require([0, 10, 30, 38].contains(count))
        let root = URL(fileURLWithPath: try #require(env["AIDES_SCALE_MIRROR"]))
        let keys = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: root.appending(path:"test-keyring.json")))
        let requests = Mutex([String]())
        let distribution = ComponentDistribution(keys: keys) { path in
            let prefix = "https://registry.aides.dev/"
            guard path.hasPrefix(prefix), !path.contains("..") else { throw URLError(.badURL) }
            requests.withLock { $0.append(path) }
            return try Data(contentsOf: root.appending(path: String(path.dropFirst(prefix.count))))
        }
        let f = try await prepare(count, distribution: distribution)
        defer { try? FileManager.default.removeItem(at: f.root) }
        requests.withLock { $0.removeAll() }
        let host = f.host
        let start = ContinuousClock.now
        let server = try await AidesService(host: host)
        let startup = elapsed(start)
        let state = await server.store.snapshot()
        try #require((state.installed?.count ?? 0) == count)
        let area = try #require(f.chat.areaID)
        try #require((state.componentMembership[area]?.count ?? 0) == count)
        let reads = Mutex(0), network = Mutex(0)
        let registry = ComponentRegistry(workspace: host.directory, onPackageRead: { _ in reads.withLock { $0 += 1 } })
        let client = ModelClient(exchange: { _ in
            network.withLock { $0 += 1 }
            throw ModelExecutionError.unavailable
        }, exchangeLines: { _, _ in
            network.withLock { $0 += 1 }
            throw ModelExecutionError.unavailable
        })
        let gateway = ModelGateway(host: host, store: server.store, chatGPT: server.chatGPT, localModels: server.localModels, client: client)
        let packageSize = try bytes(at: registry.root)
        let snapshotSize = try state.workspaceSnapshot().count
        print("SCALE installed=\(count) startup_ms=\(startup) package_B=\(packageSize) snapshot_B=\(snapshotSize) workspace_B=\(try bytes(at: host.directory)) sqlite_B=\(server.liveMetrics().storage)")
        var times = [Int](), context = [Int]()
        for text in ["Hi","你好","Hello","Thanks","谢谢"] {
            let before = ContinuousClock.now
            let input = NewMessage(text:text, modelID:f.model.id, approveCloud:false, cloudPreferenceRevision:nil,
                computerObservation:nil, attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil, selection:nil)
            _ = try await server.message(in:f.chat.id, input:input, deviceID:f.owner)
            let claim = try #require(try await server.store.claimQueuedReply())
            let runtime = AgentRuntime(claim, gateway:gateway, notifications:ReplyNotifications(), registry:registry)
            try #require(await runtime.run() == .completed)
            times.append(Int(elapsed(before).rounded()))
            let current = await server.store.snapshot()
            let calls = current.context.calls.values.filter { $0.taskID == claim.run.id }
            #expect(calls.map(\.purpose) == [.reply])
            let basis = try #require(current.context.requests[claim.run.id]?.basis)
            #expect(basis.operationGrants == nil && basis.packages.isEmpty && basis.bindings.isEmpty)
            context.append(try #require(current.context.traces[claim.run.id]?.estimatedBytes))
            #expect(current.components.receipts.isEmpty)
        }
        #expect(reads.withLock { $0 } == 0 && network.withLock { $0 } == 0)
        #expect(requests.withLock { $0.isEmpty })
        print("SCALE replies_ms=\(times) context_B=\(context) reads=\(reads.withLock { $0 }) model_transport=\(network.withLock { $0 })")
        let discovery = ContinuousClock.now
        let catalog = try OperationGateway(registry: registry).options(OptionsRequest(f.chat), device:f.owner, in:state)
        let options = catalog.options()
        let build = elapsed(discovery)
        let rank = ContinuousClock.now
        let search = catalog.ranked("Tasks")
        let query = elapsed(rank)
        if count == 0 {
            #expect(options.isEmpty && search.isEmpty)
        } else {
            #expect(catalog.operations.count > 8)
            #expect(search.contains { state.installed?[$0.binding.component]?.manifest.id == "tasks" })
        }
        #expect(reads.withLock { $0 } == 0)
        print("SCALE discovery_ms=\(build) query_ms=\(query) operations=\(catalog.operations.count) skills=\(catalog.skills.count) options=\(options.count) matches=\(search.count)")
        try await idle(server, registry:registry, distribution:distribution)
        let background = requests.withLock { $0 }
        #expect(background == (count > 0 ? [OfficialCatalog.url] : []))
        print("SCALE background=\(background.count)")
        try await largeFile(f, server:server)
    }
}

extension InstalledScaleTests {
    private func usage() throws -> (cpu: Double, peak: Int) {
        var value = rusage()
        try #require(getrusage(RUSAGE_SELF, &value) == 0)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return (seconds(value.ru_utime) + seconds(value.ru_stime), value.ru_maxrss)
    }

    private func idle(_ server: AidesService, registry: ComponentRegistry, distribution: ComponentDistribution) async throws {
        let gateway = OperationGateway(registry: registry)
        let start = ContinuousClock.now
        // Advance only the update coordinator's clock. Six checks fit within the
        // normal six-hour cache window. No external path monitor is necessary.
        for tick in 0..<6 {
            let rows = try await server.componentUpdates.scan(.periodic, service:server, gateway:gateway,
                distribution:distribution, now:start.advanced(by:.seconds(tick * 300)))
            #expect(rows.isEmpty)
        }
        let checks = elapsed(start)
        let ticks = Mutex(0)
        let jobs = Task {
            await server.jobs.start { model in
                try await server.automationTick(gateway:model)
                ticks.withLock { $0 += 1 }
            }
        }
        defer { jobs.cancel() }
        let before = try usage()
        let begin = ContinuousClock.now
        try await Task.sleep(for:.seconds(4))
        let ms = elapsed(begin)
        let after = try usage()
        let metrics = server.liveMetrics()
        jobs.cancel()
        await jobs.value
        #expect(ticks.withLock { $0 } >= 3)
        #expect(metrics.memory > 0)
        let cpu = (after.cpu - before.cpu) * 100_000 / ms
        print("SCALE checks_ms=\(checks) maintenance=\(ticks.withLock { $0 }) idle_ms=\(ms) cpu_pct=\(cpu) rss_B=\(metrics.memory) peak_B=\(after.peak)")
    }

    private func largeFile(_ fixture: Workspace, server: AidesService) async throws {
        let file = fixture.folder.appending(path:"fixture.bin")
        try #require(FileManager.default.createFile(atPath:file.path, contents:nil))
        let stream = try FileHandle(forWritingTo:file)
        defer { try? stream.close() }
        for i in 0..<128 {
            try stream.write(contentsOf:Data(repeating:UInt8(i), count:1 << 20))
        }
        try stream.close()
        let pin = try ComponentFilePin.choose(file, directory:false)
        let scope = HostFileScope(workspace:try #require(await server.store.snapshot().workspaceID),
            installation:UUID().uuidString, package:"scale", area:try #require(fixture.chat.areaID),
            binding:UUID(), generation:UUID(), version:1, device:fixture.owner, target:fixture.owner, resource:"source", caller:"view")
        let vault = HostFileVault()
        let token = try await vault.issue(HostFile(source:.external(pin), name:"fixture.bin", size:pin.size, actions:["read"]), scope:scope)
        let before = try usage()
        let chunks = Mutex(0)
        let rss = Mutex(server.liveMetrics().memory)
        let start = ContinuousClock.now
        let hash = try await vault.stream(token, scope:scope, limit:128 << 20, check:{ _ in }, consume:{ data in
            #expect(data.count == 256 << 10)
            let n = chunks.withLock { $0 += 1; return $0 }
            if n.isMultiple(of: 16) {
                let sample = server.liveMetrics().memory
                rss.withLock { $0 = max($0, sample) }
            }
        })
        let ms = elapsed(start)
        await vault.revoke(token)
        let after = try usage()
        #expect(chunks.withLock { $0 } == 512)
        #expect(hash == "ec5223559dc61ecef215c97e5b6c1a0fad4cab8530aed3de1608c6cd47892ef9")
        print("SCALE file_B=\(pin.size) chunks=\(chunks.withLock { $0 }) file_rss_B=\(rss.withLock { $0 }) stream_ms=\(ms) prefile_peak_B=\(before.peak) postfile_peak_B=\(after.peak)")
    }
}
