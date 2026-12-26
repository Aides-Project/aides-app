import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN08AirtableTests {
    let base = "app12345678901234", table = "tbl12345678901234", view = "viw12345678901234"
    let key = "fld12345678901234", hidden = "fld12345678901235", generation = UUID()
    var target: String { [base,table,view,key,hidden].joined(separator:"/") }
    var scope: AirtableScope { get throws { try AirtableScope(target, input:.object([:])) } }
    func meta(_ kind: String = "number", name: String = "Stock", options: CJ = .null) -> CJ {
        let field = CJ.object(["id":.string(key),"name":.string(name),"type":.string(kind),"options":options])
        let grid = CJ.object(["id":.string(view),"name":.string("Warehouse"),"type":.string("grid"),
                              "visibleFieldIds":.array([.string(key)])])
        let definition = CJ.object(["id":.string(table),"name":.string("Products"),"fields":.array([field]),
                                    "views":.array([grid])])
        return .object(["tables":.array([definition])])
    }

    func grid(_ kind: String = "number", name: String = "Stock", options: CJ = .null) throws -> AirtableGrid {
        try AirtableGrid(scope:scope, generation:generation, metadata:meta(kind,name:name,options:options))
    }

    func row(_ number: Int, _ value: CJ?) -> CJ {
        .object(["id":.string(String(format:"rec%014d",number)),
                 "fields":.object(value.map { [key:$0] } ?? [:])])
    }

    @Test func selectionAndTypes() throws {
        let grid = try grid()
        #expect(throws: ComponentAdapterError.denied) { try grid.field(hidden) }
        #expect(throws: ComponentAdapterError.denied) { try AirtableScope(target + "/" + key, input:.object([:])) }
        #expect(throws: ComponentAdapterError.denied) {
            try AirtableScope(target, input:.object(["resource":.string(self.base)]), writing:true)
        }
        let blank = try grid.cells(row(1,nil))
        #expect(blank[0]["state"] == .string("omitted"))
        #expect(blank[1]["state"] == .string("hidden"))
        #expect(try grid.cells(row(1,.null))[0]["state"] == .string("empty"))
        #expect(try self.grid(name:"Renamed").schema != grid.schema)
        #expect(try self.grid("date").schema != grid.schema)
        #expect(try AirtableGrid(scope:scope, generation:UUID(), metadata:meta()).schema != grid.schema)
        func encode(_ value: String, _ kind: String, clear: Bool = false) throws -> CJ {
            let choices: CJ = .array([.object(["name":.string("A")]),.object(["name":.string("B")])])
            let grid = try self.grid(kind,options:.object(["choices":choices]))
            return try grid.encode(value,field:grid.field(key),clear:clear)
        }
        #expect(try encode("2024-02-29","date") == .string("2024-02-29"))
        #expect(throws: ComponentAdapterError.invalid) { try encode("2025-02-29","date") }
        #expect(try encode("12.34","currency") == .number(12.34))
        #expect(try encode("false","checkbox") == .bool(false))
        #expect(try encode("A\nB","multipleSelects") == .array([.string("A"),.string("B")]))
        #expect(try encode("","singleSelect",clear:true) == .null)
        #expect(throws: ComponentAdapterError.invalid) { try encode("Other","singleSelect") }
        #expect(throws: ComponentAdapterError.denied) { try encode("x","formula") }
        #expect(throws: ComponentAdapterError.denied) { try encode("rec00000000000001","multipleRecordLinks") }
    }

    @Test func pagesAndViewBoundary() async throws {
        let grid = try grid()
        var seen = Set<String>(), cursor = ""
        for start in stride(from:0,to:108,by:12) {
            let page = (start..<(start+12)).map { row($0,.int($0)) }
            let api = try AirtableAPI(scope:scope, generation:generation,
                                      input:.object(["cursor":.string(cursor),"sort":.string(key)])) { command,path,query in
                guard case .get = command else { throw ComponentAdapterError.denied }
                #expect(path == [base,table])
                #expect(query.contains(.init(name:"view",value:view)))
                #expect(query.contains(.init(name:"fields[]",value:key)))
                #expect(!query.contains(.init(name:"fields[]",value:hidden)))
                #expect(query.first(where: { $0.name == "offset" })?.value == (start == 0 ? nil : "itr/\(start)"))
                #expect(query.contains(.init(name:"sort[0][field]",value:key)))
                return .object(["records":.array(page),"offset":.string("itr/\(start+12)")])
            }
            let result = try await api.list(grid)
            cursor = result.next
            seen.formUnion(result.rows.compactMap { $0["id"]?.text })
        }
        #expect(seen.count == 108)
        let leak = try AirtableAPI(scope:scope, generation:generation,input:.object([:])) { _,_,_ in
            .object(["records":.array([row(4,.int(1))])])
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await leak.find(grid,"rec00000000000001")
        }
    }

    @Test func writeBeforeAfterAndLostView() async throws {
        let grid = try grid(), old = row(105,.int(2)), new = row(105,.int(3))
        let input: CJ = .object(["id":old["id"]!, "field":.string(key), "value":.string("3"),
            "schema":.string(grid.schema), "version":.string(try grid.version(old)),
            "before":.string(try grid.preview(old)), "resource":.string(target)])
        actor Calls {
            var changed = false
            func mark() throws {
                guard !changed else { throw ComponentAdapterError.failed }
                changed = true
            }
        }
        for scenario in ["readOnly","stale","rename","lost","verified","outside"] {
            let calls = Calls()
            let api = try AirtableAPI(scope:scope,generation:generation,input:input) { command,path,query in
                if path == ["meta","bases"] {
                    let role = scenario == "readOnly" ? "read" : "edit"
                    return .object(["bases":.array([.object(["id":.string(base),"permissionLevel":.string(role)])])])
                }
                if path == ["meta","bases",base,"tables"] { return meta(name:scenario == "rename" ? "Other" : "Stock") }
                #expect(path == [base,table])
                if case .patch(let body) = command {
                    let patch = body["records"]?.list.first
                    #expect(patch?["fields"] == .object([key:.int(3)]))
                    #expect(patch?["id"] == old["id"])
                    #expect(body["typecast"] == .bool(false))
                    try await calls.mark()
                    if scenario == "lost" { throw ComponentAdapterError.unknown }
                    return .object(["records":.array([new])])
                }
                #expect(query.contains(.init(name:"view",value:view)))
                #expect(query.contains(.init(name:"filterByFormula",value:"RECORD_ID()='rec00000000000105'")))
                if await calls.changed { return .object(["records":.array(scenario == "outside" ? [] : [new])]) }
                return .object(["records":.array([scenario == "stale" ? new : old])])
            }
            switch scenario {
            case "readOnly": await #expect(throws:ComponentAdapterError.denied) { try await api.write(create:false) }
            case "stale","rename": await #expect(throws:ComponentAdapterError.conflict) { try await api.write(create:false) }
            case "lost": await #expect(throws:ComponentAdapterError.unknown) { try await api.write(create:false) }
            default:
                let outcome = try await api.write(create:false)
                #expect(outcome["status"] == .string(scenario == "outside" ? "acknowledgedOutsideView" : "verified"))
            }
            let changed = await calls.changed
            #expect(changed == ["lost","verified","outside"].contains(scenario))
        }
    }

    @Test func boundedFilterAndReadback() async throws {
        let definition = try grid()
        let query: CJ = .object(["filter":.string(key),"term":.string("3"),"predicate":.string("below")])
        #expect(try definition.filter(query) == "AND(COUNT({Stock},3.0)=2,{Stock}<3.0)")
        #expect(throws:ComponentAdapterError.invalid) {
            try self.grid(name:"Unsafe}").filter(query)
        }
        let textGrid = try grid("singleLineText")
        let term: CJ = .object(["filter":.string(key),"predicate":.string("contains"),"term":.string("x\"y")])
        #expect(try textGrid.filter(term) == "SEARCH(\"x\\\"y\",{Stock})>0")
        let old = row(1,.int(2))
        for create in [true,false] {
            var form: [String:CJ] = ["schema":.string(definition.schema),"resource":.string(target),
                "field":.string(key),"value":.string(create ? "4" : "")]
            if !create {
                form["clear"] = .bool(true)
                form["before"] = .string(try definition.preview(old))
                form["id"] = old["id"]
                form["version"] = .string(try definition.version(old))
            }
            actor Capture {
                var requests = 0
                func mutate() { requests += 1 }
            }
            let capture = Capture()
            let current = row(1,create ? .int(4) : nil)
            let api = try AirtableAPI(scope:scope,generation:generation,input:.object(form)) { command,path,query in
                if path == ["meta","bases"] {
                    return .object(["bases":.array([.object(["id":.string(base),"permissionLevel":.string("create")])])])
                }
                if path == ["meta","bases",base,"tables"] {
                    #expect(query == [.init(name:"include[]",value:"visibleFieldIds")])
                    return meta()
                }
                switch command {
                case .get:
                    let observed = await capture.requests == 0 ? old : current
                    return .object(["records":.array([observed])])
                case .post(let body):
                    #expect(create)
                    #expect(body["records"]?.list.first?["fields"] == .object([key:.int(4)]))
                    #expect(body["records"]?.list.first?["id"] == nil)
                case .patch(let body):
                    #expect(!create)
                    #expect(body["records"]?.list.first?["fields"] == .object([key:.null]))
                default: throw ComponentAdapterError.denied
                }
                await capture.mutate()
                return .object(["records":.array([current])])
            }
            let result = try await api.write(create:create)
            let mutations = await capture.requests
            #expect(mutations == 1)
            #expect(result["status"] == .string("verified"))
        }
    }

    @Test func failureBoundaries() async throws {
        let scope = try scope
        func decode(_ status: Int) throws -> CJ {
            try EcoN08.decode(.init(status:status,headers:["content-type":"application/json"],
                                     body:Data(#"{"error":"not empty"}"#.utf8)))
        }
        for status in [401,403] { #expect(throws:ComponentAdapterError.denied) { try decode(status) } }
        #expect(throws:ComponentAdapterError.limit) { try decode(429) }
        #expect(throws:ComponentAdapterError.unavailable) { try decode(503) }
        #expect(throws:ComponentAdapterError.failed) { try decode(200) }
        await #expect(throws:ComponentAdapterError.unavailable) {
            try await EcoN08.mcp(scope,pin:nil) { _,_ in throw ComponentAdapterError.failed }
        }
        let result = try await EcoN08.mcp(scope,pin:String(repeating:"0",count:64)) { args,_ in
            #expect(args["baseId"] == .string(base))
            return .object(["structuredContent":.object(["baseId":.string(base),"tableId":.string(table),
                "view":.string(view),"visibleFieldIds":.array(scope.fields.map(CJ.string)),
                "records":.array([row(7,.int(2))])])])
        }
        #expect(result["status"] == .string("partial"))
    }
}
