import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentFileCopyTests {
    typealias JSON = ComponentJSON
    private let token = String(repeating:"a",count:64)
    private var sample: JSON {
        .object(["name":.string("sample.bin"),"handle":.string(token),"size":.number(0),"digest":.string(LocalImport.digest(Data())),
                 "transfer":.string(token),"mediaType":.string("application/octet-stream"),"kind":.string("external")])
    }

    @Test func singleCurrentSelectionAndMatchingResponse() throws {
        let definition = #"{"title":"Files","dataSources":[{"id":"files","operation":"list"}],"actions":[{"id":"copy","operation":"read","input":{"handle":"$state.single","transfer":true}}],"layout":[{"type":"picker","id":"single","title":"Choose","source":"files","fields":["handle","name"]}]}"#
        let page = try ComponentPage(JSONDecoder().decode(JSON.self,from:Data(definition.utf8)))
        let action = try #require(page.action("copy"))
        let row = sample.updating("digest",nil).updating("transfer",nil)
        func select(_ rows:[JSON], list:Bool = true) throws -> JSON {
            try ComponentFileCopy.selected(action,page:page,fields:.object(["single":.string(token)]),
                data:["files":.object(["items":.array(rows)])]) { _ in list }
        }
        #expect(try select([row]) == row)
        #expect(throws:(any Error).self) { try select([]) }
        #expect(throws:(any Error).self) { try select([row,row]) }
        #expect(throws:(any Error).self) { try select([row],list:false) }
        for key in ["name","handle","transfer","digest","size","kind","mediaType"] {
            #expect(throws:(any Error).self) {
                try ComponentFileCopy(sample.updating(key,.string("other")),selected:row,epoch:UUID(),host:UUID(),device:UUID())
            }
        }
    }

    @Test func destinationIsBoundToOneApproval() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let folder = root.appending(path:"output")
        try LocalImport.makeDirectory(folder)
        let item = try ComponentFileCopy(sample,selected:sample,epoch:UUID(),host:UUID(),device:UUID())
        let other = try ComponentFileCopy(sample,selected:sample,epoch:UUID(),host:item.host,device:item.device)
        let choice = try item.choose(folder,protected:[])
        #expect(throws:(any Error).self) { try choice.access(for:other,protected:[]) { _ in } }
        #expect(throws:(any Error).self) { try choice.access(for:item,protected:[root.path]) { _ in } }
        let original = root.appending(path:"original")
        try FileManager.default.moveItem(at:folder,to:original)
        try LocalImport.makeDirectory(folder)
        #expect(throws:(any Error).self) { try choice.access(for:item,protected:[]) { _ in } }
        try Data().write(to:folder.appending(path:"Sample.BIN"))
        #expect(throws:(any Error).self) { try item.choose(folder,protected:[]) }
        let alias = root.appending(path:"alias")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:original)
        #expect(throws:(any Error).self) { try item.choose(alias,protected:[]) }
        try FileManager.default.createSymbolicLink(at:original.appending(path:item.name),withDestinationURL:folder)
        #expect(throws:(any Error).self) { try item.choose(original,protected:[]) }
    }
}
