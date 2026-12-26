import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension JiraFixture {
    static func field(_ id: String, type: String = "string", choices: [String]? = nil, required: Bool = true) -> CJ {
        var info: [String:CJ] = ["key":.string(id),"name":.string(id),"fieldId":.string(id),
            "required":.bool(required),"operations":.array([.string("set")]),"schema":.object(["type":.string(type)])]
        if let choices {
            info["allowedValues"] = .array(choices.map { .object(["id":.string($0),"name":.string("Choice " + $0)]) })
        }
        return .object(info)
    }
}

struct GroupS03cFormTests {
    typealias F = JiraFixture

    @Test func enforceFieldsAndVersion() throws {
        let metadata: [String:CJ] = [
            "summary":F.field("summary"),"resolution":F.field("resolution",type:"resolution",choices:["1","2"]),
            "description":F.field("description"),"duedate":F.field("duedate",type:"date",required:false),
            "components":F.field("components",type:"array",choices:["10","11"],required:false)
        ]
        let form = try JiraForm(scope:F.scope(),context:[],metadata:metadata,creating:true)
        let input = "resolution=1\ndescription=a=b\nduedate=2028-02-29\ncomponents=11,10"
        let fields = try form.encode(input,approved:form.version)
        #expect(fields["description"] == (try JiraValue.document("a=b")))
        #expect(fields["resolution"]?["id"] == .string("1"))
        #expect(fields["components"]?.list.count == 2)
        #expect(throws:ComponentAdapterError.conflict) { try form.encode(input,approved:"stale") }
        for bad in ["", "resolution=3\ndescription=test", input + "\nresolution=1", input + "\nproject=2",
                    input + "\nsummary=new", input.replacingOccurrences(of:"11,10",with:"11,11"),
                    input.replacingOccurrences(of:"2028",with:"2027")] {
            #expect(throws:ComponentAdapterError.invalid) { try form.encode(bad,approved:form.version) }
        }
    }

    @Test func refuseUnsafeWorkflowFields() throws {
        let form = try JiraForm(scope:F.scope(),context:[],metadata:["security":F.field("security")],creating:false)
        #expect(form.fields.first?.kind == "unsupported")
        #expect(throws:ComponentAdapterError.denied) { try form.encode("security=1",approved:form.version) }
        #expect(throws:ComponentAdapterError.invalid) { try form.encode("",approved:form.version) }
    }
}
