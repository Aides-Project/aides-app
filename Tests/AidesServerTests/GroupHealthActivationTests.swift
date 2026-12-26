#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupHealthActivationTests {
    private let routes = GroupS10a.routes + GroupS10b.routes

    /// Stage a self-contained two-source archive. No network, real account,
    /// vault entry, registered product or external component checkout needed.
    private func fixture() throws -> LocalImport {
        var files = [String: Data]()
        var connectors = [String](), views = [String]()
        for profile in ["polar", "googlehealth"] {
            let selected = routes.filter { $0.profile == profile }
            let origin = try #require(selected.first?.origin)
            connectors.append(#"{"id":"\#(profile)","name":"Source","entry":"connector/\#(profile).json"}"#)
            views.append("""
            {"id":"\(profile)","name":"Review","entry":"views/\(profile).json","requires":["connector:\(profile)"]}
            """)
            let operations = selected.map { route in
                """
                {"id":"\(route.operation)","name":"Read","effects":["read","outbound"],"availability":["view"],
                 "resources":["metric"],"connection":"\(profile)","input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"service","action":"read","version":1,
                 "profile":{"id":"\(profile)"}}}
                """
            }
            let references = try selected.map { route in
                let resource = try #require(route.scopes.first)
                return """
                {"id":"\(route.operation)","operation":"\(route.operation)","input":{"resource":"\(resource)"}}
                """
            }
            files["connector/\(profile).json"] = Data("""
            {"connections":[{"id":"\(profile)","origin":"\(origin)"}],"resources":[{"id":"metric","type":"resource"}],
             "operations":[\(operations.joined(separator: ","))]}
            """.utf8)
            files["views/\(profile).json"] = Data("""
            {"title":"@l10n:title","presentationVersion":4,"layout":[{"type":"text","text":"@l10n:title"}],
             "dataSources":[\(references.joined(separator: ","))]}
            """.utf8)
        }
        files["component.json"] = Data("""
        {"id":"health","name":"Health","version":"1.0.0","minAidesVersion":"0.8.3","schemaVersion":1,
         "connectors":[\(connectors.joined(separator: ","))],"views":[\(views.joined(separator: ","))]}
        """.utf8)
        files["locales/en.json"] = Data(#"{"title":"Review"}"#.utf8)
        return LocalImport(source: "test", files: files)
    }

    private func install(_ f: AccountFixture, registry: ComponentRegistry) async throws -> InstalledComponent {
        let token = UUID()
        let archive = try ProcessInfo.processInfo.environment["AIDES_HEALTH_COMPONENT"].map {
            try LocalImport(at: URL(filePath: $0))
        } ?? fixture()
        try archive.stage(in: f.service.host.directory, id: token)
        let before = await f.service.store.snapshot()
        let installed = try await OperationGateway(registry: registry).manage(
            .object(["action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
                     "hostCapabilities": HostCapability.advertisement]), device: f.owner.id, service: f.service)
        let id = try installed.identifier("installation")
        let state = await f.service.store.snapshot()
        var package = try #require(state.installed?[id.uuidString])
        // Synthetic review and issuer pins exist only in the disposable snapshot.
        try #require(package.manifest.id == "health")
        package.github = .init(repository: "Aides-Project/comp-health", ownerID: OfficialCatalog.ownerID,
            repositoryID: 101, version: package.manifest.version, digest: package.source)
        package.digest = package.source
        return package
    }

    private func provider(_ route: ServiceRoute, scope: String) throws -> OAuthProvider {
        let polar = route.profile == "polar"
        let review = try EcosystemOAuthReview(family: polar ? .relay : .google, component: "health",
            repositoryID: 101, scopeMap: [scope: "fixture.read"], reviewID: route.profile + ".test",
            expiresAt: polar ? Date.now.addingTimeInterval(600) : nil)
        return try OAuthProvider(id: route.profile, origin: route.origin, declaration: route.profile,
            authorize: "https://fixture.example.org/login", token: "https://fixture.example.org/token",
            client: .registered("synthetic"), scopes: [scope], ecosystem: review,
            requested: review.requested, verify: { _ in "fixture" })
    }

    @Test func partialActivationRequiresAnExclusiveManualHealthView() throws {
        let archive = try fixture()
        func installed(_ id: String) throws -> InstalledComponent {
            var files = archive.files
            let manifest = try #require(files["component.json"])
            files["component.json"] = Data(String(decoding: manifest, as: UTF8.self)
                .replacingOccurrences(of: "\"health\"", with: "\"" + id + "\"").utf8)
            let (metadata, definitions) = try PackageContract(files: files).validate()
            return InstalledComponent(manifest: metadata, source: "fixture", hashes: [:], definitions: definitions)
        }
        let health = try installed("health"), legacy = try installed("ordinary")
        let page = try #require(health.definitions?["views/polar.json"])
        func accepts(_ package: InstalledComponent, _ allowed: Set<String>, kind: EntryKind = .view,
                     connector: String = "polar", adding fields: [String:CJ] = [:]) -> Bool {
            let value = CJ.object((page.objectValue ?? [:]).merging(fields) { _, value in value })
            return package.activationReadsAvailable(value, kind: kind, entry: "polar", connector: connector, permitted: allowed)
        }
        #expect(accepts(health, ["sleep"]))
        #expect(!accepts(health, []))
        #expect(!accepts(health, ["googlesleep"]))
        #expect(!accepts(health, ["sleep"], connector: "googlehealth"))
        #expect(!accepts(health, ["sleep"], kind: .widget))
        #expect(!accepts(legacy, ["sleep"]))
        #expect(accepts(legacy, ["training", "sleep"]))
        for key in ["refresh", "configuration", "chat", "actions"] {
            #expect(!accepts(health, ["sleep"], adding: [key: .array([.string("other")])]))
        }
    }

    @Test func eachMetricActivatesIndependentlyOnEitherDevice() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let package = try await install(f, registry: registry)
        var initial = await f.service.store.snapshot()
        initial.installed?[package.storageKey] = package
        initial.components.areaMembers = [f.area.id: [package.storageKey]]
        #expect(routes.count == 5)
        for route in routes {
            let metric = try #require(route.scopes.first)
            let coordinator = OAuthCoordinator(providers: [try provider(route, scope: metric)])
            try OAuthCoordinator.$current.withValue(coordinator) {
                for device in [f.owner.id, f.remote.id] {
                    try exercise(route, metric: metric, package: package, initial: initial,
                                 fixture: f, registry: registry, device: device)
                }
            }
        }
    }

    private func exercise(_ route: ServiceRoute, metric: String, package: InstalledComponent, initial: ServerState,
                          fixture f: AccountFixture, registry: ComponentRegistry, device: UUID) throws {
        var state = initial
        let workspace = try #require(state.workspaceID)
        let area = f.area.id, account = UUID(), entry = route.profile
        let alternate = try #require(routes.first { $0.profile == entry && $0.operation != route.operation })
        let wrong = try #require(alternate.scopes.first)
        let requested = CJ.array([.string(route.operation)])
        let subject = entry == "polar" ? "polar-" + String(repeating: "a", count: 43) : "test:example"
        state.components.connections[account] = .object([
            "id": .id(account), "generation": .id(UUID()), "workspace": .id(workspace),
            "owner": .id(try HostAccount.custodian(in: state)), "installation": .string(package.storageKey),
            "entry": .string(entry), "declaration": .string(entry), "origin": .string(route.origin),
            "name": .string("Fixture"), "subject": .string(subject), "method": .string("oauth"),
            "privateNetwork": .bool(false), "permissions": .array([.string(metric)])
        ])
        func request(resource: String, operations: CJ) throws -> [String:CJ] {
            let source = CJ.object(["installation": .string(package.storageKey), "area": .id(area),
                "entry": .string(entry), "kind": .string("connector"), "enabled": .bool(true),
                "connection": .id(account), "operations": operations, "resources": .array([.string(resource)])])
            return ["activationVersion": .int(1), "workspaceID": .id(workspace), "area": .id(area),
                    "installation": .string(package.storageKey), "generation": .id(try #require(package.generation)),
                    "version": .string(package.manifest.version), "revision": .int(state.contextRevision ?? 0),
                    "hostCapabilities": HostCapability.advertisement, "presentationVersions": .array([.int(4)]),
                    "intent": .object(["repair": .bool(true), "sources": .object([entry: source]),
                                       "operations": .object([entry: operations])])]
        }
        func row(_ result: CJ) throws -> CJ {
            try #require(result["entries"]?.list.first { $0["kind"] == .string("view") && $0["entry"] == .string(entry) })
        }
        for ops in [requested, .array([.string(alternate.operation)])] {
            let invalid = try request(resource: wrong, operations: ops)
            let blocked = try state.activationPreview(.object(invalid), registry: registry, device: device)
            #expect(try row(blocked)["status"] != .string("ready"))
        }
        var fields = try request(resource: metric, operations: requested)
        let preview = try state.activationPreview(.object(fields), registry: registry, device: device)
        let review = try row(preview)
        #expect(review["status"] == .string("ready"))
        #expect(review["limited"]?.strings == routes.filter {
            $0.profile == entry && $0.operation != route.operation
        }.map(\.operation).sorted())
        let ready = preview["entries"]?.list.filter { $0["status"] == .string("ready") } ?? []
        #expect(ready.filter { $0["kind"] == .string("connector") || $0["kind"] == .string("view") }.count == 2)
        #expect(ready.allSatisfy { $0["kind"] == .string("skill") || $0["entry"] == .string(entry) })
        fields["action"] = .string("activate")
        fields["digest"] = preview["digest"]
        fields["requestID"] = .id(UUID())
        let tx = try ActivationTransaction(.object(fields), device: device, in: state)
        var withdrawn = state
        withdrawn.retireAccount(account)
        #expect(throws: (any Error).self) { try tx.review(in: withdrawn, registry: registry) }
        let reviewed = try tx.review(in: state, registry: registry)
        let receipt = try state.commitActivation(tx, preview: reviewed, registry: registry, proof: nil)
        #expect(receipt["bindings"]?.list.count == ready.count)
        let page = try #require(state.bindings?.first { $0.kind == .view })
        let connector = try state.pageConnector(page)
        let settings = try #require(state.components.settings[connector.id])
        #expect(settings["operations"] == requested)
        #expect(settings["resources"] == .array([.string(metric)]))
        #expect(settings["connection"] == .id(account))
        #expect(connector.entry == entry && page.entry == entry)
        #expect(state.components.receipts.isEmpty && state.context.pageResults.isEmpty)
        let reader = device == f.owner.id ? f.remote.id : f.owner.id
        func invocation(_ operation: String, native: Bool) -> ComponentInvocation {
            let id = UUID()
            let payload: CJ = .object(["action": .string("invoke"), "area": .id(area), "workspaceID": .id(workspace),
                "source": .string(operation), "operation": .string(operation), "requestID": .id(id),
                "binding": .id(page.id), "version": .int(page.version), "readOnly": .bool(true),
                "presentationVersion": .int(4), "hostCapabilities": HostCapability.advertisement,
                "input": .object(["resource": .string(metric), "from": .string("2025-01-01"), "to": .string("2025-01-08")])])
            return ComponentInvocation(device: reader, source: .page(page), binding: connector, payload: payload,
                settings: settings, id: id, store: f.service.store, gateway: .init(registry: registry), host: f.service.host,
                areaEpoch: state.components.areaEpochs?[area], healthReview: native)
        }
        let granted = invocation(route.operation, native: true)
        let allowed = try granted.resolve(state, name: route.operation)
        #expect(allowed["id"] == .string(route.operation))
        let display = try ServiceDisplayUse(allowed, binding: connector, input: granted.input, in: state)
        #expect(display.valid(in: state))
        #expect(throws: (any Error).self) { try invocation(route.operation, native: false).resolve(state, name: route.operation) }
        #expect(throws: (any Error).self) { try invocation(alternate.operation, native: true).resolve(state, name: alternate.operation) }
        // Withdrawing only the local metric must also invalidate the old
        // report, even though the account and its OAuth scope still exist.
        var restricted = state
        let narrower = CJ.object(["kind": .string("connector"), "entry": .string(entry), "area": .id(area),
            "installation": .string(package.storageKey), "id": .id(connector.id), "version": .int(connector.version),
            "connection": .id(account), "operations": requested, "resources": .array([.string(metric)]),
            "resourcePurposes": .object([metric: .array([])])])
        try restricted.saveBinding(narrower, registry: registry, device: reader)
        try restricted.requireActiveConnection(account)
        #expect(!display.valid(in: restricted))
        #expect(throws: (any Error).self) { try granted.resolve(restricted, name: route.operation) }
        let updated = try restricted.activeBinding(connector.id)
        #expect(throws: (any Error).self) {
            try ServiceDisplayUse(allowed, binding: updated, input: granted.input, in: restricted)
        }
        state.retireAccount(account)
        #expect(!display.valid(in: state))
        #expect(throws: (any Error).self) { try granted.resolve(state, name: route.operation) }
        #expect(throws: (any Error).self) { try tx.receipt(in: state) }
    }
}
#endif
