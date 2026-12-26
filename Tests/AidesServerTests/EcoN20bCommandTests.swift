import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN20bCommandTests {
    @Test func onlySingleVolumeLibraryActionsTakeAnEmptyPost() throws {
        func plan(_ path: [String], _ profile: String = "googlebookslibrary", action: String = "update",
                  base: String = "https://books.googleapis.com/books/v1", headers: [String:String] = [:]) throws -> ServicePlan {
            try ServiceCommand.googleBooksVolume.prepare(on: ServiceEndpoint(official: base), path: path,
                                                         action: action, headers: headers, profile: profile)
        }
        let root = ["mylibrary","bookshelves"]
        for change in ["addVolume","removeVolume"] {
            let path = root + ["2",change]
            let request = try plan(path)
            #expect(request.method == "POST" && request.body == nil && request.mutating && request.headers.isEmpty)
            #expect(throws: ComponentAdapterError.denied) { try plan(path,"googlebooks") }
            #expect(throws: ComponentAdapterError.denied) { try plan(path,action:"read") }
            #expect(throws: ComponentAdapterError.denied) { try plan(path,base:"https://books.googleapis.com") }
            #expect(throws: ComponentAdapterError.denied) { try plan(path,headers:["Accept":"text/plain"]) }
            for id in ["", "2/3", "02", "..", "１２"] {
                #expect(throws: ComponentAdapterError.denied) { try plan(root + [id,change]) }
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try plan(root + ["2","clearVolumes"]) }
    }
}
