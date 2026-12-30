import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SubagentPagedScopeTests {
    static func action(_ revision: Int? = 9) -> ComponentContextRead {
        let binding = ComponentBinding(area:UUID(),component:"Tasks",kind:.connector,entry:"list")
        let number = CJ.object(["type":.string("integer")])
        let input = CJ.object(["type":.string("object"),"properties":.object([
            "limit":number,"revision":number,"offset":number,
            "ids":.object(["type":.string("array"),"items":.object(["type":.string("string")])])
        ])])
        let descriptor = CJ.object([
            "effects":.array([.string("read")]),"input":input,
            "execution":.object(["adapter":.string("storage"),"action":.string("list")])
        ])
        return ComponentContextRead(binding:binding,id:"list",handle:"o1",title:"Tasks",parameters:"",
            revision:revision,choiceTitle:"Tasks",component:"Tasks",searchable:"Tasks",effects:"read",
            descriptor:descriptor,explicit:true,listFieldNames:["title","body"])
    }

    @Test(arguments:[false,true], [(-1,2,false),(0,0,false),(0,1,true),(0,100,true),(1,99,true),
                                  (99,1,true),(99,2,false),(100,1,false),(0,101,false)])
    func envelopeIsIndependentOfRecipient(_ local: Bool, _ sample: (Int,Int,Bool)) {
        let (offset,limit,valid) = sample
        let args = CJ.object(["offset":.int(offset),"limit":.int(limit)])
        let page = try? RecordRestriction(Self.action(),input:args,column:"title",local:local)
        #expect((page != nil) == valid)
        if let page {
            #expect(page.limit == limit && page.offset == offset && page.field == "title")
        }
    }

    @Test func bindingRevisionAndPageAreMandatory() throws {
        for input: CJ in [.object([:]), .object(["limit":.int(2),"revision":.int(8)]),
                          .object(["ids":.array([]),"limit":.int(2)]),
                          .object(["limit":.int(2),"source":.string("Notes")])] {
            #expect(throws:LookupFailure.self) {
                try RecordRestriction(Self.action(),input:input,column:nil,local:false)
            }
        }
        let query = CJ.object(["limit":.int(2)])
        #expect(throws:LookupFailure.self) { try RecordRestriction(Self.action(nil),input:query,column:nil,local:true) }
        #expect(throws:LookupFailure.self) { try RecordRestriction(Self.action(),input:query,column:"all",local:true) }
    }
}
