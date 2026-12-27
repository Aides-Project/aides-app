import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct GroupJiraFieldsTests {
    typealias J = ComponentJSON
    let resource = "jira.12345678-1234-1234-abcd-123456789012.50"
    let hash = String(repeating: "a", count: 64)
    let issue = J.object(["id": .string("100"), "title": .string("Review"), "key": .string("PROJ-1"),
                          "state": .string("Open"), "version": .string(String(repeating: "b", count: 64))])
    let transition = J.object(["id": .string("8"), "title": .string("Resolve"),
                               "from": .string("Open"), "to": .string("Done")])
    let type = J.object(["id": .string("23"), "title": .string("Bug")])

    func output(_ rows: [J]) -> J {
        .object(["site": .string("https://review.atlassian.net"), "project": .string("Test"),
                 "status": .string("ok"), "resource": .string(resource), "items": .array(rows)])
    }

    func field(_ id: String, _ kind: String, _ choices: String = "", required: Bool = true) -> J {
        .object(["id": .string(id), "title": .string(id), "kind": .string(kind),
                 "required": .bool(required), "choices": .string(choices)])
    }

    func screen(_ fields: [J]) -> J { output(fields).updating("formVersion", .string(hash)) }

    @Test func createAndValidate() throws {
        let request = try #require(JiraFields.Read.types(resource).choices(output([type])).first)
        #expect(request.input == .object(["resource": .string(resource), "type": .string("23")]))
        let fields = [field("description","text"), field("duedate","day"),
                      field("priority","option","10 · High · 1\n11 · Low"),
                      field("components","options","20 · A\n21 · B"), field("extra","unsupported",required:false)]
        let editor = try #require(JiraFields(screen(fields), for: request))
        let valid = ["description": "a=b", "duedate": "2028-02-29", "priority": "10", "components": "21,20"]
        let row = try #require(editor.submission(title: "Review", values: valid))
        #expect(row == .object(["resource": .string(resource), "type": .string("23"), "typeName": .string("Bug"),
            "title": .string("Review"), "formVersion": .string(hash),
            "values": .string("description=a=b\nduedate=2028-02-29\npriority=10\ncomponents=21,20")]))
        #expect(editor.fields[2].display("10") == "High · 1 (#10)")
        for title in ["", " ", "\n", String(repeating:"a",count:256)] {
            #expect(editor.submission(title: title, values: valid) == nil)
        }
        for (key,value) in [("description",""), ("description","body\nproject=100"), ("description","body\u{2028}a"),
                            ("priority","99"), ("priority","10,11"), ("components","20,20"), ("components","21,"),
                            ("duedate","2027-02-29"), ("extra","forged"), ("project","2"), ("type","9"),
                            ("description",String(repeating:"x",count:4096))] {
            var invalid = valid
            invalid[key] = value
            #expect(editor.submission(title: "Review", values: invalid) == nil)
        }
        for key in valid.keys {
            #expect(editor.submission(title: "Review", values: valid.filter { $0.key != key }) == nil)
        }
        let unknown = try #require(JiraFields(screen([field("security","unsupported")]), for:request))
        #expect(unknown.submission(title:"Review",values:[:]) == nil)
        #expect(unknown.submission(title:"Review",values:["security":"1"]) == nil)
    }

    @Test func transitionAndIsolation() throws {
        let source = output([issue])
        let item = try #require(JiraFields.issues(source, resource: resource, detail: true).first)
        let target = try #require(JiraFields.Target(source, resource: resource))
        let request = JiraFields.Read.transitions(target, item)
        let next = try #require(request.choices(output([transition])).first)
        #expect(next.input == .object(["resource":.string(resource), "id":.string("100"), "transition":.string("8")]))
        let editor = try #require(JiraFields(screen([]), for: next))
        let row = try #require(editor.submission(title:"",values:[:]))
        #expect(row == .object(["id": .string("100"), "version": .string(item.version), "resource": .string(resource),
            "previous": .string("Review"), "transition": .string("8"), "transitionName": .string("Resolve"),
            "from": .string("Open"), "to": .string("Done"), "formVersion": .string(hash), "values": .string("")]))
        #expect(request.choices(output([transition.updating("from", .string("Closed"))])).isEmpty)
        #expect(request.choices(output([transition, transition])).isEmpty)
        #expect(JiraFields.issues(output([issue,issue]), resource: resource, detail: false).isEmpty)
        for (key,value) in [("site","https://other.atlassian.net"), ("site","https://review.atlassian.net.evil"),
            ("resource","jira.aaaaaaaa-1234-1234-abcd-123456789012.50"), ("project","Different"),
            ("status","offline"), ("status","partial"), ("status","rateLimited")] {
            #expect(request.choices(output([transition]).updating(key,.string(value))).isEmpty)
            #expect(JiraFields(screen([]).updating(key,.string(value)),for:next) == nil)
        }
    }

    @Test func rejectMalformedScreens() throws {
        let request = try #require(JiraFields.Read.types(resource).choices(output([type])).first)
        let day = field("day","day")
        for fields in [[day,day], [day.updating("required",nil)], [field("summary","text")],
            [field("x=y","text")], [field("text","json")], [field("choice","option","")],
            [field("choice","options","10 · A\n10 · B")], [field("choice","options","A · B")],
            [field("choice","option","11 · A\n12 · B\n")], [field("day","day","11 · A")]] {
            #expect(JiraFields(screen(fields),for:request) == nil)
        }
        #expect(JiraFields(output([]),for:request) == nil)
        #expect(JiraFields(screen([]).updating("formVersion",.string("old")),for:request) == nil)
    }
}
