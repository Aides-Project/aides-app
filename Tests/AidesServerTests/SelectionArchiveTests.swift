#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension SelectionSourceTests {
    /// Install both unmodified archives in a disposable service. Exercise the
    /// page gateway used by the sheet, including persistence and retry safety.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_PACKAGES"] != nil))
    func dictionaryVocabularyToApprovedFlashcard() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_SELECTION_PACKAGES"]))
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let area = try #require(fixture.chat.areaID)
        func configure(_ name:String, _ version:String, _ slot:String, _ view:String) async throws
            -> (page:ComponentBinding, connector:ComponentBinding, dataset:UUID, generation:UUID) {
            let file = root.appending(path:"pkg-\(name)/dist/\(name)-\(version).zip")
            let zip = try Data(contentsOf:file)
            let sum = try String(contentsOf:file.appendingPathExtension("sha256"),encoding:.utf8)
            #expect(sum.contains(LocalImport.digest(zip)))
            let archive = try ComponentArchive.unpack(zip)
            return try await service.store.update { state in
                try registry.install(archive,state:&state)
                let package = try #require(state.installed?.values.first(where:{ $0.manifest.id == name }))
                try registry.verifyContents(package)
                let key = package.storageKey
                var members = state.components.areaMembers ?? [:]
                members[area,default:[]].append(key)
                state.components.areaMembers = members
                let dataset = try state.editDataset(.object(["action":.string("createDataset"),"area":.id(area),
                    "name":.string(slot),"schema":.string(slot),"installation":.string(key),"entry":.string(name)]),
                    in:registry).identifier("dataset")
                let grant = CJ.object(["dataset":.id(dataset),"permissions":.array([.string("read"),.string("manage")])])
                let operations = name == "dictionary" ? ["list","entries"] : ["list","save"]
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area),
                    "kind":.string("connector"),"entry":.string(name),"slots":.object([slot:grant]),
                    "operations":.array(operations.map(CJ.string))]),registry:registry)
                let binding = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"kind":.string("view"),
                    "entry":.string(view),"connector":.id(binding.id)]),registry:registry)
                return try (#require(state.bindings?.last),binding,dataset,#require(package.generation))
            }
        }
        let source = try await configure("dictionary","1.0.0","vocabulary","vocabulary")
        let target = try await configure("flashcards","1.1.0","flashcards","flashcards")
        let before = await service.store.snapshot()
        let catalog = try before.componentCatalog(.object(["area":.id(area),"hostCapabilities":HostCapability.advertisement]))
        #expect(catalog["selectionHandoffs"] == .bool(true))
        #expect(catalog["bindings"]?.list.first(where:{ $0["id"] == .id(source.connector.id) })?["selectionRestricted"] == .bool(false))
        let workspace = try #require(before.workspaceID)
        let proof = CJ.object(["workspace":.id(workspace),"generation":.id(source.generation),
            "page":.id(source.page.id),"version":.int(source.page.version),
            "connector":.id(source.connector.id),"connectorVersion":.int(source.connector.version)])
        let set = try #require(before.components.datasets[target.dataset])
        let key = UUID(), id = UUID()
        let row = CJ.object(["id":.id(id),"question":.string("refraction"),"answer":.string("My note"),
                             "nextDate":.string("2026-12-25"),"interval":.int(1)])
        let common:[String:CJ] = ["area":.id(area),"binding":.id(target.page.id),"version":.int(target.page.version),
            "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4)]
        var fields = common.merging(["action":.string("invoke"),"requestID":.id(key),"selectionSource":proof,
            "operation":.string("save"),"source":.string("selection-save"),"readOnly":.bool(false),
            "input":.object(["revision":.int(set.revision),"records":.array([row])])]) { _,v in v }
        let payload = CJ.object(fields)
        fields["area"] = .id(UUID())
        let wrongArea = CJ.object(fields)
        await #expect(throws:(any Error).self) { try await service.invokePage(wrongArea,device:fixture.owner) }
        let review = try await service.invokePage(payload,device:fixture.owner)
        #expect(review["status"] == .string("waiting"))
        #expect(review["approval"] == .id(key))
        #expect(await service.store.snapshot().components.datasets[target.dataset]?.revision == set.revision)
        let approve = CJ.object(common.merging(["action":.string("approve"),"approval":.id(key),"allow":.bool(true)]) { _,v in v })
        let response = try await service.invokePage(approve,device:fixture.owner)
        #expect(response["status"] == .string("ok"))
        #expect(response["data"]?["changed"] == .int(1))
        #expect(response["data"]?["revision"] == .int(set.revision+1))
        await #expect(throws:(any Error).self) { try await service.invokePage(approve,device:fixture.owner) }
        let persisted = try #require(try StateStore<ServerState>.readExisting(directory:registry.workspace))
        let cards = try #require(persisted.components.datasets[target.dataset]?.records["flashcards"])
        #expect(cards.count == 1 && cards.first?["id"] == .id(id))
        #expect(cards.first?["question"] == .string("refraction") && cards.first?["answer"] == .string("My note"))
        #expect(cards.first?["document"] == nil && cards.first?["location"] == nil)
        #expect(persisted.components.datasets[source.dataset]?.revision == before.components.datasets[source.dataset]?.revision)
    }
}
#endif
