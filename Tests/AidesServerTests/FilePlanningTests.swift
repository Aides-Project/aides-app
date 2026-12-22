import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FilePlanningTests {
    private let scope = FilePlanning.Scope(binding: UUID(), version: 1, resource: "grant")
    private let directory = CJ.string(Host.token())

    private func operation(_ action: String, _ profile: String = "") -> CJ {
        .object(["adapter":.string("host"), "capability":.string("file"), "action":.string(action),
                 "profile":.object(["id":.string(profile)])])
    }

    private func listing(_ count: Int) -> CJ {
        .object(["directory":directory, "items":.array((0..<count).map { i in
            .object(["name":.string("Sample \(i).txt"), "size":.int(200), "handle":.string(Host.token())])
        }), "more":.bool(false), "offset":.int(count)])
    }

    @Test func saveRestoresOnlyTheUnchangedStagedFile() throws {
        var session = FilePlanning()
        let file = CJ.object(["kind":.string("staged"), "name":.string("Copy.pdf"), "size":.int(26),
                              "digest":.string(Host.token()), "mediaType":.string("application/pdf"),
                              "handle":.string(Host.token())])
        let format = CJ.object(["adapter":.string("host"), "capability":.string("format"), "action":.string("transform")])
        let output = try session.project(.object(["file":file]), input:.object([:]), scope:scope, execution:format)
        let copy = try #require(output.planning["file"])
        #expect(copy["handle"] != file["handle"])
        #expect(output.evidence["file"]?["handle"] == nil)
        for (action, key) in [("create","handle"), ("update","staged")] {
            let input = CJ.object([key:copy])
            #expect(try session.resolve(input, scope:scope, execution:operation(action))[key] == file)
            var changed = try #require(copy.objectValue)
            changed["size"] = .int(27)
            #expect(throws:ComponentAdapterError.denied) {
                try session.resolve(.object([key:.object(changed)]), scope:scope, execution:operation(action))
            }
            #expect(throws:ComponentAdapterError.denied) {
                try session.resolve(input, scope:scope, execution:operation("read"))
            }
            #expect(throws:ComponentAdapterError.denied) {
                try session.resolve(input, scope:.init(binding:scope.binding,version:2,resource:"grant"), execution:operation(action))
            }
        }
    }

    @Test func referencesAreLocalToAttemptBindingResourceAndRole() throws {
        var current = FilePlanning()
        let list = listing(2)
        let result = try current.project(list, input:.object([:]), scope:scope, execution:operation("list"))
        let token = try #require(list["items"]?.list.first?["handle"])
        let alias = try #require(result.planning["items"]?.list.first?["handle"])
        let read = operation("read")
        let input = CJ.object(["handle":alias])
        #expect(try current.resolve(input, scope:scope, execution:read)["handle"] == token)
        #expect(throws:ComponentAdapterError.denied) { try FilePlanning().resolve(input, scope:scope, execution:read) }
        for wrong in [FilePlanning.Scope(binding:UUID(),version:1,resource:"grant"),
                      .init(binding:scope.binding,version:2,resource:"grant"),
                      .init(binding:scope.binding,version:1,resource:"other")] {
            #expect(throws:ComponentAdapterError.denied) { try current.resolve(input, scope:wrong, execution:read) }
        }
        for wrong in [token, try #require(result.planning["directory"]), try #require(result.planning["handles"])] {
            #expect(throws:ComponentAdapterError.denied) {
                try current.resolve(.object(["handle":wrong]), scope:scope, execution:read)
            }
        }
        let arbitrary = CJ.object(["adapter":.string("http")])
        #expect(throws:ComponentAdapterError.denied) { try current.resolve(input, scope:scope, execution:arbitrary) }
        let format = CJ.object(["adapter":.string("host"), "capability":.string("format"), "action":.string("transform")])
        let edit = CJ.object(["handle":alias, "params":.object(["handle":alias]), "attachments":.array([alias])])
        let resolved = try current.resolve(edit, scope:scope, execution:format)
        #expect(resolved["params"] == edit["params"] && resolved["attachments"] == .array([token]))
        #expect(result.evidence["items"]?.list.first?["handle"] == nil && result.evidence["directory"] == nil)
        for raw in [token, directory] {
            #expect(try !String(decoding:JSONEncoder.sortedComponent(result.planning),as:UTF8.self).contains(raw.text))
        }
    }

    @Test func pageAndProposalRoundTripWithoutTokenReplay() throws {
        var current = FilePlanning()
        let list = listing(32)
        let page = try current.project(list, input:.object([:]), scope:scope, execution:operation("list")).planning
        let batch = CJ.object(["handles":try #require(page["handles"]), "directory":try #require(page["directory"])])
        let resolved = try current.resolve(batch, scope:scope, execution:operation("read","rename"))
        let tokens = try #require(list["items"]?.list.compactMap { $0["handle"] })
        #expect(resolved["handles"] == .array(tokens) && resolved["directory"] == directory)
        let moves = CJ.array(tokens.enumerated().map { index, token in
            .object(["handle":token, "directory":directory, "name":.string("Week-\(index).txt")])
        })
        #expect(try JSONEncoder.sortedComponent(moves).count > 4096)
        for status in ["ready", "conflict"] {
            let rows = CJ.array(tokens.map { _ in .object(["status":.string(status)]) })
            let value = CJ.object(["items":rows, "proposals":moves])
            let preview = try current.project(value, input:resolved, scope:scope, execution:operation("read","rename"))
            #expect(preview.evidence["proposals"] == nil)
            guard status == "ready" else { #expect(preview.planning["proposals"] == nil); continue }
            let input = CJ.object(["items":try #require(preview.planning["proposals"])])
            #expect(try JSONEncoder.sortedComponent(input).count < 64)
            #expect(try current.resolve(input, scope:scope, execution:operation("move"))["items"] == moves)
            #expect(throws:ComponentAdapterError.denied) {
                try current.resolve(input, scope:scope, execution:operation("create"))
            }
        }
    }

    @Test func longListsPreserveExactOffsetAndWholeRows() throws {
        var current = FilePlanning()
        let value = listing(200)
        let page = try current.project(value, input:.object(["offset":.int(7)]), scope:scope, execution:operation("list"))
        let items = try #require(page.planning["items"]?.list)
        #expect(!items.isEmpty && items.count < 200 && page.planning["more"] == .bool(true))
        #expect(page.planning["offset"] == .int(items.count + 7))
        #expect(page.planning["handles"] == nil)
        #expect(try JSONEncoder.sortedComponent(page.planning).count <= 8192)
        #expect(items.map { $0["name"] } == value["items"]?.list.prefix(items.count).map { $0["name"] })
    }

    @Test func oversizedPreviewDoesNotOfferAnUnreviewableBatch() throws {
        var current = FilePlanning()
        let rows = (0..<32).map { _ in CJ.object(["status":.string("ready")]) }
        let proposals = (0..<32).map { i in
            CJ.object(["name":.string(String(repeating:"x",count:160) + String(i)),
                       "handle":.string(Host.token()),"directory":directory])
        }
        let value = CJ.object(["items":.array(rows),"proposals":.array(proposals)])
        let result = try current.project(value,input:.object([:]),scope:scope,execution:operation("read","rename"))
        #expect(result.partial && result.planning["proposals"] == nil)
        #expect(result.evidence["reason"]?.text.contains("fewer") == true)
    }

    @Test func stagedFormatFileUsesOnlyTheHostIssuedReference() throws {
        var current = FilePlanning()
        let page = try current.project(listing(1),input:.object([:]),scope:scope,execution:operation("list"))
        let format = CJ.object(["adapter":.string("host"), "capability":.string("format"), "action":.string("transform")])
        let token = CJ.string(Host.token())
        let raw = CJ.object(["file":.object(["name":.string("A.docx"),"handle":token,"kind":.string("staged")])])
        let result = try current.project(raw,input:.object([:]),scope:scope,execution:format)
        let alias = try #require(result.planning["file"]?["handle"])
        #expect(alias != token && result.evidence["file"]?["handle"] == nil)
        let save = CJ.object(["handle":alias,"name":.string("B.docx"),"directory":try #require(page.planning["directory"])])
        let expanded = try current.resolve(save,scope:scope,execution:operation("create"))
        #expect(expanded["handle"] == token && expanded["directory"] == directory)
    }
}
