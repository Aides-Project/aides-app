#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Only enabled explicitly, against the two pinned packages built by component-mirror.mjs.
/// The test catalog has a throwaway trust root. Every distribution request is intercepted.
struct RealComponentFixture {
    static var enabled: Bool { ProcessInfo.processInfo.environment["AIDES_REAL_COMPONENTS"] != nil }
    // Empty fixtures are created before admission, never by changing a
    // dataset after its revision has been pinned to a turn.
    @TaskLocal static var emptyLists = Set<Package>()
    enum Package: String, CaseIterable, Sendable {
        case tasks, notes
        var skill: String { self == .tasks ? "tasks" : "noteguide" }
        var label: String { self == .tasks ? "Tasks" : "Notes" }
        var revision: String {
            self == .tasks ? "b185519e5f10cfbcbfe5325691494ff50ad3dd30e60367331b9098160b368302"
                : "1c1923f3f2f416363ba06871fa4a8a6549639d0d8b32474a74d9d1bafd6fbed8"
        }
        var ids: [String] { ["17","42","93"].map { (self == .tasks ? "T" : "N") + $0 } }
        var titles: [String] { self == .tasks ? ["Kite","Cedar","Pine"] : ["Kite","Lake","Orchid"] }
        var records: [CJ] {
            ids.indices.map { i in
                var fields: [String:CJ] = ["id":.string(ids[i]), "title":.string(titles[i])]
                if self == .tasks {
                    fields["status"] = .string(i == 1 ? "done" : "open")
                    fields["priority"] = .string(i == 1 ? "normal" : "high")
                    fields["due"] = .string("2027-04-0" + String(i + 1))
                } else {
                    fields["body"] = .string(["Quartz","Drift","Spruce"][i])
                    fields["tags"] = .string(i == 1 ? "red" : "blue")
                    fields["source"] = .object([:])
                }
                return .object(fields)
            }
        }
    }
    enum Damage { case none, signature, archive }
    let service: AidesService
    let owner: UUID
    let peer: UUID
    let area: Area
    let chat: Chat
    let model: ModelProfile
    let registry: ComponentRegistry
    let source: ComponentDistribution

    static func isolated<T>(_ damage: Damage = .none, mirrorDirectory: URL? = nil,
                            syntheticSubscription: Bool = false, syntheticResponses: Bool = false,
                            subscriptionWindow: Int = 65_536,
                            _ body: (Self) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appending(path: "components-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror: URL
        if let mirrorDirectory { mirror = mirrorDirectory }
        else { mirror = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_REAL_COMPONENTS"])) }
        let ring = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: mirror.appending(path:"test-keyring.json")))
        try #require(Array(ring.keys) == ["component-probe"])
        let source = ComponentDistribution(keys:ring) { url in
            let prefix = "https://registry.aides.dev/"
            guard url.hasPrefix(prefix), !url.contains(".."),
                  url == OfficialCatalog.url || url.hasPrefix(prefix + "packages/") else { throw URLError(.badURL) }
            let path = mirror.appending(path:String(url.dropFirst(prefix.count)))
            let bytes = try Data(contentsOf:path)
            if damage == .signature, url == OfficialCatalog.url {
                var envelope = try JSONDecoder().decode([String:String].self,from:bytes)
                envelope["signature"] = Data(repeating: 0,count:64).base64EncodedString()
                return try JSONEncoder().encode(envelope)
            }
            if damage == .archive && url != OfficialCatalog.url { return Data(bytes.dropLast()) }
            return bytes
        }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
                                         "AIDES_MODEL_CACHE_DIR":root.appending(path:"models").path],
                            deviceDescription: syntheticResponses ? .init(family: .mini) : .current)
        let service: AidesService
        if syntheticResponses {
            guard !syntheticSubscription else { throw SubagentAPI.Failure.invalidFixture }
            service = try await SubagentAPI.service(host)
        } else if syntheticSubscription {
            service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(subscriptionWindow)"# }
        } else {
            service = try await AidesService(host:host)
        }
        let owner = try await service.pair(code:host.createInvite(), name:"Studio").deviceID
        let peer = try await service.pair(code:host.createInvite(), name:"Laptop").deviceID
        let area = Area(name:"Workshop", icon:.book, sortOrder:0)
        let chat = Chat(title:"Synthetic", role:.task, areaID:area.id)
        let model = ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"component-probe")
        try await service.store.update { state in
            state.app.models = [model]
            state.app.areas = [area]
            state.app.chats = [chat]
            state.revise()
        }
        return try await body(Self(service:service,owner:owner,peer:peer,area:area,chat:chat,model:model,
                                   registry:ComponentRegistry(workspace:host.directory),source:source))
    }

    @discardableResult
    func manage(_ action: String, _ fields: [String:CJ] = [:]) async throws -> CJ {
        let state = await service.store.snapshot()
        var input = fields
        input["revision"] = .int(state.contextRevision ?? 0)
        input["action"] = .string(action)
        if action != "join" { input["hostCapabilities"] = HostCapability.advertisement }
        return try await OperationGateway(registry:registry).manage(.object(input),device:owner,service:service,distribution:source)
    }

    struct Enabled: Sendable {
        let package: Package
        let key: String
        let dataset: UUID
        let connector: UUID
        let skill: UUID
    }
    func install(_ package: Package, eligibleForSubscription: Bool = false) async throws -> Enabled {
        let index = try await manage("index")
        let id = package.rawValue
        let entry = try #require(index["entries"]?.list.first { $0["id"] == .string(id) })
        try #require(entry["commit"] == .string(package.revision))
        var input: [String:CJ] = ["delivery":.string("registry"), "catalogEntry":entry]
        for field in ["workspaceID","deviceID","catalogRevision","registryVersion"] { input[field] = index[field] }
        let result = try await manage("install",input)
        let key = try result.field("installation")
        let item = try #require(await service.store.snapshot().installed?[key])
        try #require(item.github?.official == true && item.manifest.id == id)
        try registry.verifyContents(item)
        try await manage("join",["installation":.string(key),"workspaceID":try #require(index["workspaceID"]),
                                 "area":.id(area.id),"generation":.id(try #require(item.generation))])
        let created = try await manage("createDataset",["installation":.string(key),"entry":.string(id),
            "area":.id(area.id),"name":.string(package.label)])
        let dataset = try created.identifier("dataset")
        let initial = ComponentBinding(area:area.id,component:key,kind:.connector,entry:id)
        let operations = try #require(item.definition(initial)?["operations"]?.list)
        let read = try #require(operations.first { $0["id"] == .string("list") })
        try #require(read["availability"]?.strings.contains("agent") == true && read["effects"]?.strings == ["read"])
        let properties = try #require(read["input"]?["properties"]?.objectValue)
        try #require(Set(properties.keys) == ["limit","offset","filter","where","sort","descending","revision","ids"])
        let save = try #require(operations.first { $0["id"] == .string("save") })
        // Seed only this disposable dataset via the installed storage adapter. The chat
        // receives no write grant, OAuth credential, system permission or external source.
        let seed = Self.emptyLists.contains(package) ? [] : package.records
        try await service.store.update { state in
            var data = try #require(state.components.datasets[dataset])
            for row in seed {
                let records = CJ.object(["records":.array([row]),"revision":.int(data.revision)])
                try ComponentSchema.check(records,try #require(save["input"]))
                _ = try data.perform(try #require(save["execution"]), input:records,effects:Set(save["effects"]?.strings ?? []),
                                     installation:try #require(item.installation))
            }
            try data.validate()
            state.components.datasets[dataset] = data
            state.revise()
        }
        var binding: [String:CJ] = ["installation":.string(key), "area":.id(area.id)]
        if eligibleForSubscription { binding["eligible"] = .bool(true) }
        try await manage("bind",["binding":.object(binding.merging([
            "kind":.string("connector"), "entry":.string(id), "name":.string(package.label),
            "dataset":.id(dataset), "operations":.array([.string("list")])
        ]) { _, new in new })])
        binding["kind"] = .string("skill")
        binding["entry"] = .string(package.skill)
        try await manage("bind",["binding":.object(binding)])
        let state = await service.store.snapshot()
        let bindings = (state.bindings ?? []).filter { $0.component == key && $0.area == area.id && $0.enabled }
        let connector = try #require(bindings.first { $0.entry == id && $0.kind == .connector })
        let skill = try #require(bindings.first { $0.entry == package.skill && $0.kind == .skill })
        try #require(state.components.settings[connector.id]?["operations"]?.strings == ["list"])
        let catalog = try ComponentContextRead.available(connector, package:item,state:state,basis:nil,offset:0)
        try #require(catalog.map(\.id) == ["list"])
        return Enabled(package:package,key:key,dataset:dataset,connector:connector.id,skill:skill.id)
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct RealComponentTests {
    @Test func installation() async throws {
        try await RealComponentFixture.isolated { f in
            for package in RealComponentFixture.Package.allCases {
                let item = try await f.install(package)
                let state = await f.service.store.snapshot()
                let rows = try #require(state.components.datasets[item.dataset]?.records[package.rawValue])
                #expect(rows.compactMap { $0["id"]?.text } == package.ids)
            }
        }
    }
    @Test func rejectsChangedCatalogAndArchive() async throws {
        for damage in [RealComponentFixture.Damage.signature, .archive] {
            try await RealComponentFixture.isolated(damage) { f in
                if damage == .archive { _ = try await f.manage("index") }
                await #expect(throws: (any Error).self) { _ = try await f.install(.tasks) }
                #expect(await f.service.store.snapshot().installed?.isEmpty != false)
            }
        }
    }
}
#endif
