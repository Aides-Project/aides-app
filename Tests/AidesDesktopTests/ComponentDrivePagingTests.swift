import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentDrivePagingTests {
    typealias JSON = ComponentJSON
    let fields = JSON.object(["folder":.string("F"),"query":.string(""),"offset":.number(0),"localOffset":.number(0)])
    let source = JSON.object(["id":.string("cloud"),"operation":.string("browse"),"input":.object([
        "folder":.string("$state.folder"),"query":.string("$state.query"),"offset":.string("$state.offset")])])
    let response = JSON.object(["resource":.string("D/F"),"version":.string("v1"),"folder":.string("F"),
                                "status":.string("partial"),"next":.number(63)])
    var listing: ComponentDriveListing {
        let storage = ComponentStorageContext(profile:.onedrive,account:.null,
            binding:.object(["resources":.array([.string("D/F")])]))
        return .init(epoch:UUID(),storage:storage,browse:source,local:"host",paged:true)
    }

    @Test func usesExactPreviousOffsetsAndRejectsStaleButtons() throws {
        let listing = listing
        var cursor = ComponentDrivePaging()
        var state = fields, data = ["cloud":response]
        func page() throws -> ComponentDrivePaging.Page {
            try #require(cursor.page("cloud",listing:listing,fields:state,data:data))
        }
        func move(_ direction: ComponentDrivePaging.Direction) throws {
            let offered = try page()
            let stateChange = cursor.move(direction,on:offered,listing:listing,fields:state,data:data)
            state = try #require(stateChange)
        }
        let first = try page()
        #expect(first.number == 1 && !first.allows(.previous))
        try move(.next)
        #expect(state["offset"] == .number(63))
        #expect(cursor.move(.next,on:first,listing:listing,fields:state,data:data) == nil)
        #expect(try page().next == nil)
        data["cloud"] = response.updating("next",.number(71))
        try move(.next)
        #expect(state["offset"] == .number(71))
        #expect(try page().number == 3)
        data["cloud"] = response.updating("version",.string("v2"))
        #expect(!cursor.current(listing,fields:state,data:data))
        data["cloud"] = response.updating("next",nil)
        try move(.previous)
        #expect(state["offset"] == .number(63))
        try move(.first)
        #expect(state == fields && cursor.current(listing,fields:state,data:data))
    }

    @Test func noGuessingFromSummaryItemsOrOtherRoots() {
        let cursor = ComponentDrivePaging(), listing = listing
        for bad in [response.updating("next",nil).updating("summary",.array([response])),
                    response.updating("next",nil).updating("items",.array([response])),
                    response.updating("next",.number(0)), response.updating("next",.number(0.5)),
                    response.updating("next",.number(10001)), response.updating("next",.string("100")),
                    response.updating("status",.string("restricted")),response.updating("resource",.string("D/f")),
                    response.updating("folder",.string("f")),response.updating("version",nil)] {
            #expect(cursor.page("cloud",listing:listing,fields:fields,data:["cloud":bad])?.next == nil)
        }
        let legacy = ComponentDriveListing(epoch:listing.epoch,storage:listing.storage,browse:source.updating("input",nil),
                                           local:nil,paged:false)
        #expect(!legacy.allowsBlank("query"))
        #expect(cursor.page("cloud",listing:legacy,fields:fields,data:["cloud":response]) == nil)
        #expect(cursor.page("host",listing:legacy,fields:fields,data:[:]) == nil)
    }

    @Test func independentLocalFilePagesAndChangedSearch() throws {
        var cursor = ComponentDrivePaging()
        let listing = listing
        let result = JSON.object(["more":.bool(true),"offset":.number(50)])
        let data = ["host":result,"cloud":response]
        #expect(cursor.page("host",listing:listing,fields:fields,data:["host":result.updating("more",.bool(false))])?.next == nil)
        let first = try #require(cursor.page("host",listing:listing,fields:fields,data:data))
        let localChange = cursor.move(.next,on:first,listing:listing,fields:fields,data:data)
        let local = try #require(localChange)
        let remote = try #require(cursor.page("cloud",listing:listing,fields:local,data:data))
        let bothChange = cursor.move(.next,on:remote,listing:listing,fields:local,data:data)
        let both = try #require(bothChange)
        #expect(local["localOffset"] == .number(50) && both["offset"] == .number(63))
        #expect(!listing.changed(from:local,to:both))
        for key in ["query","folder"] {
            let updated = both.updating(key,.string("new"))
            #expect(listing.changed(from:both,to:updated))
            let reset = cursor.reset(listing,fields:updated)
            #expect(reset["offset"] == .number(0) && reset["localOffset"] == .number(50))
            #expect(cursor.page("cloud",listing:listing,fields:reset,data:[:])?.number == 1)
        }
        let last = try #require(cursor.page("host",listing:listing,fields:local,data:data))
        #expect(last.number == 2 && last.next == nil)
        #expect(cursor.move(.previous,on:last,listing:listing,fields:local,data:data) == fields)
    }
}

extension ComponentDrivePagingTests {
    @Test func emptyQueryListsOnlyTheExactApprovedSource() async throws {
        let fake = source.updating("id",.string("unrelated"))
        let page = try ComponentPage(.object(["title":.string("Drive"), "dataSources":.array([fake,source]),
            "layout":.array([.object(["type":.string("text"),"text":.string("Files")])])]))
        let listing = listing
        #expect(listing.allowsBlank("folder") && listing.allowsBlank("query"))
        #expect(!listing.allowsBlank("destination"))
        for granted in [false,true] {
            var invoked = [String]()
            let batch = try await PageReadBatch.load(page,fields:fields,drive:granted ? listing : nil,
                invoke:{ operation in
                    invoked.append(operation.fieldID)
                    let input = try ComponentPage.parameters(operation,state:fields,row:.null)
                    #expect(input["offset"] == .number(0) && input["query"] == .string(""))
                    return .object(["status":.string("ok"),"data":response])
                },accept:{ _ in true },purge:{ _ in Issue.record("Unexpected denial") })
            #expect(invoked == (granted ? ["cloud"] : []))
            #expect(batch.data["unrelated"]?.items("items") == [])
            #expect((batch.data["cloud"] == response) == granted)
        }
    }

    @Test func rowReviewCannotSurviveNavigation() throws {
        var form = ComponentActionForm()
        form.fields = fields
        _ = try form.begin(source,row:.object(["id":.string("same")]),data:[:])
        form.result = .object(["handle":.string("reviewed")])
        form.clearSubmission()
        #expect(form.fields == fields && form.submittedRow == nil && form.submittedFields == nil)
        #expect(form.actionID == nil && form.result == nil)
    }
}

extension ComponentDrivePagingTests {
    @Test func failedAndMismatchedDirectoryReadsCannotPublishPrivateRowsOrOffers() throws {
        let listing = listing
        for invalid in [response.updating("status",.string("restricted")),response.updating("folder",.string("f")),
                        response.updating("resource",.string("other")),response.updating("version",.string(""))] {
            var batch = PageReadBatch(data:["cloud":invalid,"host":response],offers:["cloud":[response]])
            let accepted = listing.validate(&batch,fields:fields)
            #expect(!accepted && batch.offers.isEmpty && batch.data["host"] == nil)
            #expect(batch.data["cloud"]?["resource"] == nil && batch.data["cloud"]?["next"] == nil)
            if invalid.text("status") == "restricted" {
                #expect(batch.data["cloud"]?["status"] == .string("restricted"))
            } else { #expect(batch.data.isEmpty && !batch.failures.isEmpty) }
        }
    }
}
