import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupMetSelectionTests {
    private func output(_ rows: [ComponentJSON], status: String = "ok") -> ComponentJSON {
        .object(["source": .string("met"), "language": .string("en"), "status": .string(status),
                 "fetched": .string("2026-12-26T10:20:00Z"), "items": .array(rows)])
    }

    private func detail(_ id: String, open: Bool = true) -> ComponentJSON {
        let page = "https://www.metmuseum.org/art/collection/search/" + id
        return output([.object([
            "objectID": .string(id), "title": .string("Untitled"), "objectURL": .string(page),
            "metadataDate": .string("2025-02-23T00:00:01.002Z"), "openImage": .bool(open),
            "objectDate": .string("ca. 1700–1710"), "medium": .string("Woodblock"),
            "citation": .string("The Metropolitan Museum of Art. " + page),
            "preview": .string("excluded"), "ticket": .string("excluded")
        ])])
    }

    @Test func selectionUsesOnlyFormFieldsAndKeepsOtherResults() throws {
        var records = MetChoices()
        var form = ComponentActionForm(fields: .object([
            "departmentId": .string(""), "objectID": .string(""), "query": .string("prints")
        ]))
        let list = output([.object(["departmentId": .string("9"), "displayName": .string("Drawings")])])
        #expect(records.receive(action: "departments", result: list, fields: form.fields) == true)
        let department = try #require(records.departments.first)
        let chosen = records.select(department, department: true, fields: form.fields)
        form.fields = try #require(chosen)
        #expect(form.fields.text("departmentId") == "9" && form.actionID == nil)
        let page = output((1...500).map { .object(["objectID": .string(String($0))]) }, status: "refine")
        form.result = page.updating("next", .string("consumed"))
        #expect(records.receive(action: "next", result: page, fields: form.fields) == true)
        for i in [0, 499, 1] {
            let chosen = records.select(records.hits[i], department: false, fields: form.fields)
            form.fields = try #require(chosen)
            #expect(form.result == nil && form.actionID == nil)
            let id = String(i + 1)
            #expect(form.fields.text("objectID") == id && form.fields.text("query") == "prints")
            if i == 499 {
                #expect(records.receive(action: "object", result: output([], status: "missing"), fields: form.fields) == true)
                #expect(records.candidate == nil && records.works.map(\.id) == ["1"])
            } else {
                #expect(records.receive(action: "object", result: detail(id), fields: form.fields) == true)
                records.include(try #require(records.candidate))
            }
        }
        #expect(records.hits.count == 500 && records.works.map(\.id) == ["1","2"])
        let stale = records.hits[22]
        records.edited(from: form.fields, to: form.fields.updating("medium", .string("silk")))
        #expect(records.select(stale, department: false, fields: form.fields) == nil)
        #expect(records.hits.isEmpty && records.candidate == nil && records.works.count == 2)
    }

    @Test func manualComparisonIsBoundedAndRightsChangesInvalidateOnlyThisID() throws {
        var choices = MetChoices()
        for id in ["1","2","3","4"] {
            let fields = ComponentJSON.object(["objectID": .string(id)])
            #expect(choices.receive(action: "object", result: detail(id), fields: fields) == true)
            let work = try #require(choices.candidate)
            #expect(work.title == "Untitled" && work.date == "ca. 1700–1710" && work.medium == "Woodblock")
            #expect(!String(reflecting: work).contains("excluded"))
            choices.include(work)
            choices.include(work)
        }
        #expect(choices.works.map(\.id) == ["1","2","3"])
        let old = choices.works[1]
        let fields = ComponentJSON.object(["objectID": .string("2")])
        #expect(choices.receive(action: "object", result: detail("2", open: false), fields: fields) == true)
        choices.include(old)
        #expect(choices.works.map(\.id) == ["1","3"])
        choices.include(try #require(choices.candidate))
        #expect(choices.works.last?.wasOpen == false)
        choices.remove("1")
        #expect(choices.works.map(\.id) == ["3","2"])
        choices.remove(nil)
        #expect(choices.works.isEmpty)
    }

    @Test func rejectAliasesMalformedResponsesAndUnreviewedRoutes() {
        var choices = MetChoices()
        let fields = ComponentJSON.object(["objectID": .string("7")])
        for response in [detail("8"), detail("7").updating("source", .string("saved")),
                         detail("7").updating("fetched", nil), output([])] {
            #expect(choices.receive(action: "object", result: response, fields: fields) == false)
        }
        for ids in [["007"],["0"],["2","2"],["12345678901"],["5?"]] {
            let response = output(ids.map { .object(["objectID": .string($0)]) })
            #expect(choices.receive(action: "search", result: response, fields: fields) == false)
        }
        let action = ComponentJSON.object(["id": .string("object"), "operation": .string("object"),
            "input": .object(["objectID": .string("$state.objectID")])])
        let execution = ComponentJSON.object(["adapter": .string("host"), "version": .number(1),
            "action": .string("read"), "capability": .string("service"), "profile": .object(["id": .string("met")])])
        let op = ComponentJSON.object(["id": .string("object"), "effects": .array([.string("read"),.string("outbound")]),
            "availability": .array([.string("view")]), "execution": execution])
        #expect(MetSelection.permits(action, operation: op))
        for other in [op.updating("availability", .array([.string("agent")])), op.updating("connection", .string("x")),
                      op.updating("execution", execution.updating("profile", nil)), op.updating("effects", .array([]))] {
            #expect(!MetSelection.permits(action, operation: other))
        }
        #expect(!MetSelection.permits(action.updating("id", .string("saved")), operation: op))
        #expect(!MetSelection.permits(action.updating("input", fields), operation: op))
    }
}
