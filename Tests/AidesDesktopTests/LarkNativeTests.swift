import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct LarkNativeTests {
    typealias J = ComponentJSON
    let pin = J.string(String(repeating:"a",count:64))
    let other = J.string(String(repeating:"b",count:64))

    func action(_ name: String) throws -> J {
        let keys = try #require(LarkNativeAccess.inputs[name])
        let refs = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string("$state." + $0)) })
        return .object(["id":.string(name),"operation":.string(name),"input":.object(refs)])
    }

    func start(_ source: String) throws -> ComponentActionForm {
        let folder = J.string(source + ".tenant.folder")
        let fields = J.object(["resource":folder,"query":.string(""),"page":.string("1")])
        var form = ComponentActionForm(fields:fields)
        _ = try form.begin(action("search"),row:.null,data:[:])
        let docs = J.object(["id":.string("doc"),"type":.string("docx")])
        let base = J.object(["id":.string("base"),"type":.string("bitable")])
        form.result = .object(["resource":folder,"source":.string(source),"status":.string("ok"),"items":.array([docs,base])])
        return form
    }

    func advance(_ form: inout ComponentActionForm, _ transition: LarkRequest?, _ rows: [J],
                 _ extra: [String:J] = [:]) throws -> LarkSelection {
        let request = try #require(transition)
        let result = try #require(form.result)
        let prepared = try #require(try request.prepare(action(request.operation),fields:form.fields))
        let actual = try form.begin(prepared.action,row:prepared.row,data:[:])
        #expect(actual == request.input)
        #expect(actual["_column"] == nil && actual["_schema"] == nil && actual["_selection"] == nil)
        var response = J.object(["resource":.string(result.text("resource")),"source":.string(result.text("source")),
                                 "status":.string("ok"),"items":.array(rows)])
        for (key,value) in extra { response = response.updating(key,value) }
        form.result = response
        return try #require(LarkSelection(form,source:result.text("source")))
    }

    @Test(arguments:["feishu","lark"])
    func revisionsAndCurrentLeaseOnly(_ source: String) throws {
        var form = try start(source)
        let search = try #require(LarkSelection(form,source:source))
        #expect(LarkSelection(form,source:source == "feishu" ? "lark" : "feishu") == nil)
        #expect(search.open(search.rows[0].updating("id",.string("other"))) == nil)
        let metadata: [String:J] = ["document":.string("$state.value"),"revision":.string("19"),"version":pin]
        let blocks = try advance(&form,search.open(search.rows[0]),[],metadata)
        #expect(blocks.append("a\nb") == nil && blocks.filter("../foreign") == nil)
        let focused = try advance(&form,blocks.filter("block1"),[.object(["id":.string("block1")])],metadata)
        #expect(focused.appliedFilter == "block1" && focused.filter("")?.input.text("block") == "")
        let append = try #require(focused.append("$row.title"))
        #expect(append.input["version"] == pin && append.input["revision"] == .string("19"))
        #expect(append.input["document"] == .string("$state.value") && append.input["text"] == .string("$row.title"))
        let receipt: J = .object(["id":.string("block2"),"type":.string("paragraph"),"title":.string("$row.title")])
        let finished = try advance(&form,append,[receipt],["id":.string("block2"),"verified":.bool(true),
                                                            "revision":.string("20"),"version":other])
        #expect(finished.verified && !finished.ready && finished.append("again") == nil)
        form.fields = form.fields.updating("resource",.string(source + ".tenant.other"))
        #expect(LarkSelection(form,source:source) == nil)
    }

    @Test(arguments:["feishu","lark"])
    func baseRequiresCurrentFieldAndRow(_ source: String) throws {
        var form = try start(source)
        let search = try #require(LarkSelection(form,source:source))
        let tables = try advance(&form,search.open(search.rows[1]),[.object(["id":.string("tbl1")])])
        let views = try advance(&form,tables.open(tables.rows[0]),[.object(["id":.string("vew1")])])
        let field = J.object(["id":.string("fld1"),"title":.string("Stage"),"type":.string("3"),
                              "editable":.bool(true),"options":.string("opt1=A\nopt2=B=C")])
        let fields = try advance(&form,views.open(views.rows[0]),[field],["schema":pin])
        let row: J = .object(["id":.string("rec1"),"title":.string("Todo"),"editable":.bool(true),
                              "value":.string("A"),"before":.string("A"),"version":other])
        let response: [String:J] = ["field":.string("fld1"),"fieldName":.string("Stage"),"schema":pin,"next":.string("2")]
        let records = try advance(&form,fields.open(field),[row],response)
        #expect(records.currentSchema && records.editable(row))
        #expect(!records.editable(row.updating("id",.string("rec2"))))
        #expect(records.change(nil,creating:false,value:"opt2") == nil)
        #expect(records.change(row,creating:true,value:"opt2") == nil)
        #expect(records.change(row,creating:false,value:"opt1") == nil)
        #expect(records.change(row,creating:false,value:"B=C") == nil)
        #expect(records.change(nil,creating:true,value:"opt2")?.input["version"] == nil)
        #expect(records.filter("new")?.input.text("page") == "1")
        #expect(records.turn(to:3) == nil && records.turn(to:2) != nil)
        var filteredForm = form
        let filtered = try advance(&filteredForm,records.filter("Todo"),[row],response)
        #expect(filtered.appliedFilter == "Todo" && filtered.turn(to:2)?.input.text("query") == "Todo")
        for state in ["offline","rateLimited"] {
            filteredForm.result = filtered.result.updating("status",.string(state))
            let unavailable = try #require(LarkSelection(filteredForm,source:source))
            #expect(!unavailable.ready && unavailable.change(row,creating:false,value:"opt2") == nil)
            #expect(unavailable.change(nil,creating:true,value:"opt2") == nil && unavailable.turn(to:2) == nil)
        }
        let update = try #require(records.change(row,creating:false,value:"opt2"))
        #expect(update.input["schema"] == pin && update.input["version"] == other)
        #expect(update.input["before"] == row["before"] && update.input.text("record") == "rec1")
        let changed = try #require(form.result)
        for failure in [changed.updating("fieldName",.string("Renamed")),changed.updating("schema",other),
                        changed.updating("field",.string("fld2")), changed.updating("items",.array([row.updating("before",nil)]))] {
            form.result = failure
            let stale = try #require(LarkSelection(form,source:source))
            #expect(stale.change(row,creating:false,value:"opt2") == nil)
            if !stale.currentSchema {
                #expect(stale.change(nil,creating:true,value:"opt2") == nil && stale.turn(to:2) == nil)
            }
        }
        form.result = changed
        let finished = try advance(&form,update,[row.updating("value",.string("B=C"))],
                                   ["verified":.bool(true),"id":.string("rec1")])
        #expect(finished.verified && !finished.ready)
        form.result = finished.result.updating("verified",.bool(false))
        #expect(LarkSelection(form,source:source)?.verified == false)
    }

    @Test func fieldTypesAndOptions() throws {
        let row = J.object(["id":.string("fld"),"title":.string("Task"),"editable":.bool(true)])
        for (type,good,bad) in [("1","Hello"," "),("2","3.75","NaN"),("3","aa","aa,bb"),("4","aa,bb","aa,aa"),
                                ("5","0","tomorrow"),("7","false","1"),("11","me","ou_other")] {
            let column = try #require(LarkNativeColumn(row.updating("type",.string(type))
                .updating("options",.string("aa=A\nbb=B"))))
            #expect(column.display(good) != nil && column.display(bad) == nil)
        }
        #expect(LarkNativeColumn(row.updating("type",.string("20")))?.editable == false)
        #expect(LarkNativeColumn(row.updating("type",.string("3")).updating("options",.string("aa=A\naa=B"))) == nil)
    }

    @Test(arguments:["feishu","lark"])
    func deniedWhenGrantChanges(_ source: String) throws {
        let id = J.string(UUID().uuidString), folder = source + ".tenant.folder"
        let entry = J.string(source), install = J.string("install")
        let operations = J.array([.string("create")])
        let binding = J.object(["kind":.string("view"),"enabled":.bool(true),"entry":entry,"connector":.string("C"),
                                "installation":install,"area":.string("A"),"connectorVersion":.number(1)])
        let connector = J.object(["id":.string("C"),"kind":.string("connector"),"enabled":.bool(true),"entry":entry,
                                  "installation":install,"connection":id,"operations":operations,"resources":.array([.string(folder)]),
                                  "area":.string("A"),"version":.number(1)])
        let origin = try #require(LarkNativeAccess.origins[source])
        let account = J.object(["id":id,"entry":entry,"declaration":entry,"method":.string("oauth"),
                                "installation":install,"serviceOperations":operations,"origin":.string(origin)])
        let op = J.object(["id":.string("create"),"connection":entry,"availability":.array([.string("view")]),
                           "resources":.array([.string("folder")]),"execution":.object(["adapter":.string("host"),
                           "version":.number(1),"capability":.string("service"),"profile":.object(["id":entry]),
                           "action":.string("create")])])
        func permits(_ link: J, _ identity: J) -> Bool {
            LarkNativeAccess.granted(op,connector:link,account:identity,binding:binding,resource:folder)
        }
        #expect(permits(connector,account))
        for key in ["id","entry","declaration","installation","origin","method","serviceOperations"] {
            #expect(!permits(connector,account.updating(key,.string("other"))))
        }
        for key in ["entry","installation","area","version","connection","operations","resources","enabled","availableOperations","dataPurposes","resourcePurposes"] {
            #expect(!permits(connector.updating(key,.array([])),account))
        }
    }
}
