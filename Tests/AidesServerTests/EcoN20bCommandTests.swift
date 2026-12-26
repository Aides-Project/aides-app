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
            #expect(request.method == "POST" && request.body == Data() && request.mutating && request.headers.isEmpty)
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

extension EcoN20bCommandTests {
    @Test func attributionRightsAndDistributionAreIndependent() throws {
        typealias Review = GoogleBooksDistribution
        #expect(throws: ComponentAdapterError.unavailable) { try Review.require() }
        for incomplete in [Review(brandedResultsReview:0, rightsContactReview:2, fees:.free),
                           Review(brandedResultsReview:1, rightsContactReview:0, fees:.free),
                           Review(brandedResultsReview:1, rightsContactReview:2, fees:.writtenPermission(0))] {
            #expect(throws: ComponentAdapterError.unavailable) { try Review.require(incomplete) }
        }
        try Review.require(Review(brandedResultsReview:1, rightsContactReview:2, fees:.free))
        try Review.require(Review(brandedResultsReview:1, rightsContactReview:2, fees:.writtenPermission(3)))
    }

    @Test func mutationReviewShowsAccountVolumeShelfAndPublicRisk() throws {
        let input = CJ.object(["resource":.string("2"), "volume":.string("vol-2"), "shelf":.string("To Read"),
                               "visibility":.string("PUBLIC"),"revision":.string(String(repeating:"a",count:64))])
        let text = try EcoN20b.approval(input, operation:"add", account:"Fixture")
        for value in ["Fixture","vol-2","#2","To Read","PUBLIC","nicknames","可能公开"] {
            #expect(text.contains(value))
        }
        #expect(throws:ComponentAdapterError.invalid) { try EcoN20b.approval(input,operation:"clear",account:"Fixture") }
    }
}
