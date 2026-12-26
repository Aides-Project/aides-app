#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Opt in with an isolated comp-*/dist mirror containing both reviewed versions.
/// No provider, desktop permission, model, command or personal document is needed.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ComponentActivationMatrixTests {
    // Versions are pinned so stale dist directories cannot silently shrink coverage.
    private static let packages = [
        ("calendar", "1.4.0", "1.5.0"),
        ("cloudflare", "1.0.0", "1.1.0"),
        ("contacts", "1.0.0", "1.1.0"),
        ("data-tools", "1.0.0", "1.1.0"),
        ("dictionary", "1.0.0", "1.1.0"),
        ("documents", "1.1.0", "1.2.0"),
        ("email", "1.0.0", "1.1.0"),
        ("files", "1.3.0", "1.4.0"),
        ("finance", "1.3.0", "1.4.0"),
        ("flashcards", "1.1.0", "1.2.0"),
        ("git", "1.0.0", "1.1.0"),
        ("github", "1.3.0", "1.4.0"),
        ("google-drive", "1.0.0", "1.1.0"),
        ("habits", "1.0.0", "1.1.0"),
        ("journal", "1.0.0", "1.1.0"),
        ("library", "1.3.0", "1.4.0"),
        ("log-viewer", "1.0.0", "1.1.0"),
        ("maps", "1.0.0", "1.1.0"),
        ("mathematics", "1.0.0", "1.1.0"),
        ("music", "1.0.0", "1.1.0"),
        ("notes", "1.1.0", "1.2.0"),
        ("notion", "1.0.0", "1.1.0"),
        ("onedrive", "1.1.0", "1.2.0"),
        ("pdf", "1.0.0", "1.1.0"),
        ("photos", "1.0.0", "1.1.0"),
        ("presentations", "1.1.0", "1.2.0"),
        ("reminders", "1.1.0", "1.2.0"),
        ("rss", "1.0.0", "1.1.0"),
        ("shortcuts", "1.0.0", "1.1.0"),
        ("spreadsheets", "1.1.0", "1.2.0"),
        ("system-monitor", "1.0.0", "1.1.0"),
        ("tasks", "1.0.0", "1.1.0"),
        ("terminal", "1.3.0", "1.4.0"),
        ("time-tracker", "1.0.0", "1.1.0"),
        ("translator", "1.1.0", "1.2.0"),
        ("vercel", "1.0.0", "1.1.0"),
        ("weather", "1.1.0", "1.2.0"),
        ("webdav", "1.1.0", "1.2.0"),
    ]

    private struct Workspace {
        let f: OperationFixture
        let registry: ComponentRegistry
        let area: UUID
        let second = Area(name: "Other", icon: .book, sortOrder: 1)

        init() async throws {
            let fixture = try await OperationFixture()
            do {
                f = fixture
                registry = ComponentRegistry(workspace: fixture.service.host.directory, testImports: true)
                area = try #require(fixture.chat.areaID)
                let other = second
                try await fixture.service.store.update {
                    $0.app.areas.append(other)
                    $0.contextRevision = 0
                }
            } catch {
                fixture.cleanup()
                throw error
            }
        }

        @discardableResult
        func call(_ action: String, _ fields: [String:CJ], device: UUID? = nil) async throws -> CJ {
            var body = fields
            body["action"] = .string(action)
            if body["revision"] == nil { body["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0) }
            return try await OperationGateway(registry: registry).manage(.object(body), device: device ?? f.peer, service: f.service)
        }

        func install(_ name: String, _ version: String, replacing: UUID? = nil) async throws -> InstalledComponent {
            let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
            let file = URL(fileURLWithPath: root).appending(path: "comp-\(name)/dist/\(name)-\(version).zip")
            let sum = try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)
            let data = try Data(contentsOf: file)
            try #require(sum.split(separator: " ").first.map(String.init) == LocalImport.digest(data))
            var args = ["zip": CJ.string(data.base64EncodedString())]
            args["installation"] = replacing.map(CJ.id)
            let id = try await call("install", args).identifier("installation")
            let state = await f.service.store.snapshot()
            let package = try #require(state.installed?[id.uuidString])
            try registry.verifyContents(package)
            #expect(package.manifest.id == name && package.manifest.version == version)
            if let replacing { #expect(replacing == id) }
            return package
        }

        func fields(_ package: InstalledComponent, in target: UUID? = nil,
                    intent: [String:CJ] = [:]) async throws -> [String:CJ] {
            let state = await f.service.store.snapshot()
            return [
                "activationVersion": .int(1), "workspaceID": .id(try #require(state.workspaceID)),
                "area": .id(target ?? area), "installation": .id(try #require(package.installation)),
                "generation": .id(try #require(package.generation)), "version": .string(package.manifest.version),
                "revision": .int(state.contextRevision ?? 0), "hostCapabilities": HostCapability.advertisement,
                "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": .object(intent)
            ]
        }

        @discardableResult
        func commit(_ fields: [String:CJ], _ preview: CJ) async throws -> ServerState {
            var request = fields
            request["digest"] = .string(try #require(preview["digest"]?.stringValue))
            request["requestID"] = .id(UUID())
            let first = try await call("activate", request)
            let second = try await call("activationReceipt", request)
            #expect(first == second)
            let saved = await f.service.store.snapshot()
            #expect(saved.contextRevision == (fields["revision"]?.intValue ?? -1) + 1)
            #expect(saved.components.rules.isEmpty && saved.components.connections.isEmpty)
            #expect(saved.components.directories.isEmpty && saved.documents?.isEmpty != false)
            return saved
        }
    }

    private func key(_ row: CJ) -> String {
        (row["kind"]?.text ?? "") + ":" + (row["entry"]?.text ?? "")
    }

    private func verifyPreview(_ package: InstalledComponent, preview: CJ) throws {
        let rows = try #require(preview["entries"]?.arrayValue)
        let names = package.manifest.entries.map { $0.0.rawValue + ":" + $0.1.id }
        #expect(rows.map(key).sorted() == names.sorted())
        for row in rows {
            let ref = key(row)
            if row["status"] != .string("ready") {
                #expect(row["reason"]?.text.isEmpty == false, "\(ref)")
            }
            guard row["kind"] == .string("connector") else { continue }
            let entry = try #require(package.manifest.connectors?.first { $0.id == row["entry"]?.text })
            let ops = try #require(package.definitions?[entry.entry]?["operations"]?.arrayValue)
            let declared = Set(ops.compactMap { $0["id"]?.stringValue })
            let selected = Set(row["selected"]?.strings ?? [])
            let effective = Set(row["operations"]?.strings ?? [])
            #expect(selected == declared, "\(ref)")
            #expect(effective.isSubset(of: selected), "\(ref)")
            #expect((row["status"] == .string("ready")) == !effective.isEmpty, "\(ref)")
            for op in ops {
                let id = try op.field("id")
                let option = try #require(row["options"]?.list.first { $0["id"] == .string(id) }, "\(ref)/\(id)")
                #expect(option["effects"] == op["effects"])
                #expect(option["availability"] == op["availability"])
                #expect(option["selected"] == .bool(true))
                #expect(option["available"] == .bool(effective.contains(id)))
                if !effective.contains(id) {
                    #expect((option["reason"] ?? row["reason"])?.text.isEmpty == false, "\(ref)/\(id)")
                }
                let adapter = op["execution"]?["adapter"]?.text
                if adapter == "storage" || (adapter == "javascript" && op["connection"] == nil && op["resources"] == nil) {
                    #expect(effective.contains(id), "\(ref)/\(id)")
                }
                if adapter == "cli" || op["connection"] != nil || op["execution"]?["capability"] == .string("apple") {
                    #expect(!effective.contains(id), "\(ref)/\(id)")
                }
            }
        }
    }

    @Test(arguments: packages)
    func fresh(_ name: String, _ previous: String, _ version: String) async throws {
        let w = try await Workspace()
        defer { w.f.cleanup() }
        let package = try await w.install(name, version)
        let fields = try await w.fields(package)
        let preview = try await w.call("activationPreview", fields)
        try verifyPreview(package, preview: preview)
        let connector = try #require(package.manifest.connectors?.first)
        let forged: CJ = .object([connector.id: .array([.string("undeclared")])])
        let invalid = try await w.fields(package, intent: ["operations": forged])
        await #expect(throws: (any Error).self) { try await w.call("activationPreview", invalid) }
        let cancelled = await w.f.service.store.snapshot()
        #expect(cancelled.componentMembership.isEmpty && cancelled.bindings?.isEmpty != false)
        #expect(cancelled.components.datasets.isEmpty && cancelled.components.settings.isEmpty)
        #expect(cancelled.contextRevision == fields["revision"]?.intValue)
        let saved = try await w.commit(fields, preview)
        #expect(saved.componentMembership[w.area] == [package.storageKey])
        let entries = try #require(preview["entries"]?.arrayValue)
        let active = entries.filter { $0["status"] == .string("ready") }
        let bindings = saved.bindings ?? []
        #expect(bindings.map { $0.kind.rawValue + ":" + $0.entry }.sorted() == active.map(key).sorted())
        for dataset in saved.components.datasets.values {
            #expect(dataset.area == w.area && dataset.manager == package.installation)
            #expect(dataset.records.values.allSatisfy { $0.isEmpty })
        }
        for binding in bindings {
            #expect(binding.area == w.area && binding.enabled && !binding.eligible && binding.projects.isEmpty)
            switch binding.kind {
            case .connector:
                let row = try #require(active.first { key($0) == "connector:" + binding.entry })
                let allowed = Set(saved.components.settings[binding.id]?["operations"]?.strings ?? [])
                #expect(allowed == Set(row["operations"]?.strings ?? []))
                for op in package.definition(binding)?["operations"]?.list ?? [] where allowed.contains(op["id"]?.text ?? "") {
                    guard let execution = op["execution"], execution["adapter"] == .string("storage") else { continue }
                    #expect(try saved.storageAccess(binding, execution: execution).dataset.area == w.area)
                }
            case .skill: #expect(binding.manual)
            case .widget, .view: try await verifyPage(w, saved, package, binding)
            }
        }
        let other = try await w.fields(package, in: w.second.id)
        let review = try await w.call("activationPreview", other)
        try verifyPreview(package, preview: review)
        let both = try await w.commit(other, review)
        #expect(both.componentMembership[w.second.id] == [package.storageKey])
        #expect(both.components.datasets.values.filter { $0.area == w.second.id }.count == saved.components.datasets.count)
        let scope = fields.filter { ["workspaceID","area","installation","generation"].contains($0.key) }
        try await w.call("leave", scope)
        try await w.call("join", scope, device: w.f.owner)
        let rejoined = await w.f.service.store.snapshot()
        #expect(rejoined.bindings?.contains(where: { $0.area == w.area }) != true)
        #expect(Set(rejoined.components.datasets.keys) == Set(both.components.datasets.keys))
        #expect(rejoined.bindings?.filter { $0.area == w.second.id }.count ?? 0 == bindings.count)
        let repair = try await w.fields(package, intent: ["repair": .bool(true)])
        let offered = try await w.call("activationPreview", repair)
        for row in offered["entries"]?.list ?? [] where active.map(key).contains(key(row)) {
            #expect(row["status"] != .string("ready"), "\(key(row))")
        }
        print("ACTIVATION-MATRIX \(name) \(version) " + entries.map { row in
            let status = row["status"]?.text ?? "missing"
            let reason = row["reason"]?.text ?? "-"
            let operations = row["operations"]?.strings.sorted().joined(separator: ",") ?? ""
            return "\(key(row))=\(status)/\(reason)/\(operations)"
        }.joined(separator: " "))
    }

    private func verifyPage(_ w: Workspace, _ saved: ServerState, _ package: InstalledComponent,
                            _ binding: ComponentBinding) async throws {
        let definition = try #require(package.definition(binding))
        var fields: [String:CJ] = [
            "binding": .id(binding.id), "area": .id(binding.area), "version": .int(binding.version),
            "hostCapabilities": HostCapability.advertisement
        ]
        fields["presentationVersion"] = definition["presentationVersion"]
        let page = fields
        if binding.kind == .widget {
            #expect(saved.components.widgetLayout?[binding.id]?["hidden"] == .bool(true))
            await #expect(throws: (any Error).self) { try await w.call("page", page) }
            let current = await w.f.service.store.snapshot()
            let item: CJ = .object(["id": .id(binding.id), "version": .int(binding.version),
                                    "size": .string("medium"), "name": .string(""), "hidden": .bool(false)])
            try await w.call("widgetLayout", ["area": .id(w.area), "items": .array([item]),
                                              "widgetRevision": .int(current.components.widgetRevision ?? 0)])
            let visible = await w.f.service.store.snapshot()
            #expect(visible.components.settings == saved.components.settings)
        }
        let result = try await w.call("page", fields, device: w.f.owner)
        #expect(result["page"] == definition)
        let reads = definition["dataSources"]?.list ?? []
        let actions = definition["actions"]?.list ?? []
        if !reads.isEmpty || !actions.isEmpty {
            let parent = try saved.pageConnector(binding)
            let permitted = Set(saved.components.settings[parent.id]?["operations"]?.strings ?? [])
            for read in reads {
                let op = try read.field("operation")
                #expect(permitted.contains(op), "\(binding.entry)/\(op)")
            }
        }
    }

    @Test(arguments: packages)
    func upgrade(_ name: String, _ previous: String, _ version: String) async throws {
        let w = try await Workspace()
        defer { w.f.cleanup() }
        let old = try await w.install(name, previous)
        let id = try #require(old.installation)
        let connector = try #require(old.manifest.connectors?.first)
        let ops = try #require(old.definitions?[connector.entry]?["operations"]?.arrayValue)
        let names = ops.compactMap { $0["id"]?.stringValue }
        let closed = try #require(names.contains("delete") ? "delete" : names.last)
        let enabled = names.filter { $0 != closed }
        let chosen: CJ = .object([connector.id: .array(enabled.map(CJ.string))])
        let fields = try await w.fields(old, intent: ["operations": chosen])
        let preview = try await w.call("activationPreview", fields)
        let entry = "connector:" + connector.id
        let target = try #require(preview["entries"]?.list.first { key($0) == entry })
        #expect(Set(target["selected"]?.strings ?? []) == Set(enabled))
        let saved = try await w.commit(fields, preview)
        let reopened = try await AidesService(host: w.f.service.host)
        let fromDisk = await reopened.store.snapshot()
        #expect(fromDisk.components.settings == saved.components.settings)
        let intent: CJ = .object(["repair": .bool(true)])
        var review = fields
        review["revision"] = .int(fromDisk.contextRevision ?? 0)
        review["intent"] = intent
        review["action"] = .string("activationPreview")
        let gateway = OperationGateway(registry: w.registry)
        let repair = try await gateway.manage(.object(review), device: w.f.owner, service: reopened)
        try verifyClosed(repair, entry: entry, operation: closed)
        let current = try await w.install(name, version, replacing: id)
        #expect(current.generation != old.generation)
        await #expect(throws: (any Error).self) { try await w.call("activationPreview", fields) }
        let updated = try await w.fields(current, intent: ["repair": .bool(true)])
        let checked = try await w.call("activationPreview", updated, device: w.f.owner)
        try verifyClosed(checked, entry: entry, operation: closed)
        let final = await w.f.service.store.snapshot()
        for binding in final.bindings ?? [] where binding.entry == connector.id && binding.kind == .connector {
            #expect(final.components.settings[binding.id]?["operations"]?.strings.contains(closed) != true)
        }
    }

    private func verifyClosed(_ preview: CJ, entry: String, operation: String) throws {
        let row = try #require(preview["entries"]?.list.first { key($0) == entry })
        #expect(row["selected"]?.strings.contains(operation) != true, "\(entry)/\(operation)")
        #expect(row["operations"]?.strings.contains(operation) != true, "\(entry)/\(operation)")
    }
}
#endif
