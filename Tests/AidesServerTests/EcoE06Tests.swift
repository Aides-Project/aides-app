import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE06Tests {
    static let file = "AB_12"
    static func page(_ id: String, _ text: String = "Same") -> CJ {
        .object(["objectId":.string(id),"pageType":.string("SLIDE"),
                 "slideProperties":.object(["notesPage":.string("DO NOT RETURN")]),
                 "pageElements":.array([
                    .object(["objectId":.string("box_"+id),"shape":.object([
                        "shapeType":.string("TEXT_BOX"),
                        "text":.object(["textElements":.array([
                            .object(["textRun":.object(["content":.string(text+"\n")])])
                        ])])
                    ])])
                 ])])
    }
    static func deck(_ revision: String = "r1", _ order: [String] = ["p","two","third"]) -> CJ {
        .object(["presentationId":.string(file),"title":.string("Budget"),
                 "revisionId":.string(revision),"slides":.array(order.map { page($0) })])
    }
    static func edit(_ kind: String, _ shape: String = "", _ value: String = "", _ position: Int = 3) -> CJ {
        .object(["kind":.string(kind),"slide":.string("p"),"shape":.string(shape),
                 "value":.string(value),"position":.int(position)])
    }
    @Test func identityOrderAndNotes() throws {
        let deck = try SlidesDeck(Self.deck(), id:Self.file)
        let result = try deck.outline(batch:1)
        #expect(result["slides"]?.list.map { $0["slide"]?.text } == ["p","two","third"])
        #expect(!String(describing:result).contains("DO NOT RETURN"))
        #expect(throws: ComponentAdapterError.self) { try SlidesDeck(Self.deck(), id:"ab_12") }
        #expect(throws: ComponentAdapterError.self) { try SlidesDeck(Self.deck("r",["p","p"]), id:Self.file) }
        #expect(throws: ComponentAdapterError.self) { try deck.selected("notes") }
    }
    @Test func optimisticReviewAndExactTarget() throws {
        let deck = try SlidesDeck(Self.deck(), id:Self.file)
        let input = Self.edit("move")
        let change = try SlidesChange(deck,input:input,scope:"owner")
        #expect(change.requests.first?["updateSlidesPosition"]?["insertionIndex"] == .int(3))
        #expect(change.body["writeControl"]?["requiredRevisionId"] == .string("r1"))
        let review = change.review
        #expect(try SlidesChange(deck,input:input,scope:"other").review != review)
        let moved = try SlidesDeck(Self.deck("r2",["two","third","p"]), id:Self.file)
        #expect(try SlidesChange(moved,input:Self.edit("move","","",1),scope:"owner").review != review)
        #expect(try change.verify(moved)["slide"] == .string("p"))
        #expect(throws: ComponentAdapterError.self) { try change.verify(deck) }
        #expect(throws: ComponentAdapterError.self) {
            try SlidesChange(deck,input:Self.edit("text","box_two","wrong"),scope:"owner")
        }
        let text = try SlidesChange(deck,input:Self.edit("text","box_p","复核📊"),scope:"owner")
        #expect(text.requests.count == 2)
        #expect(text.requests.last?["insertText"]?["objectId"] == .string("box_p"))
        #expect(text.preview["overflowRisk"] == .bool(true))
        #expect(throws: ComponentAdapterError.self) {
            try SlidesChange(deck,input:Self.edit("text","box_p",String(repeating:"x",count:1025)),scope:"owner")
        }
    }
    @Test func channelsAreDisjoint() {
        let routes = EcoE06.routes
        #expect(routes.count == 13)
        for route in routes {
            #expect(route.scopes == ["file"])
            #expect(route.requiresResource == (route.operation != "create"))
            if route.profile == "googleslidesagent" {
                #expect(route.callers == ["agent"])
                #expect(route.uses == [.display,.localModel])
                #expect(!["open","create","export"].contains(route.operation))
            } else {
                #expect(route.callers == ["view"])
                #expect(route.uses == (route.operation == "export" ? [.display,.storage] : [.display]))
            }
        }
    }
}

extension EcoE06Tests {
    static func response(_ body: CJ, _ status: Int = 200) throws -> ServiceResponse {
        ServiceResponse(status:status,headers:["content-type":"application/json; charset=UTF-8"],
                        body:try JSONEncoder().encode(body))
    }

    @Test func createAndReadNewFileOnce() async throws {
        let created = CJ.object(["presentationId":.string(Self.file),"title":.string("Brief")])
        let api = SlidesAPI(id:"",scope:"B",input:.object(["title":.string("Brief")]),channel:.human({ cmd,path,query in
            #expect(query.first?.value == "presentationId,title")
            switch cmd {
            case .post(let value):
                #expect(value == .object(["title":.string("Brief")]))
                #expect(path.isEmpty)
            case .get: #expect(path == [Self.file])
            default: throw ComponentAdapterError.invalid
            }
            return try Self.response(created)
        },{ _ in throw ComponentAdapterError.denied }))
        let result = try await api.create()
        #expect(result == .object(["id":.string(Self.file),"title":.string("Brief")]))
    }

    @Test func verifyOfficialPageAndThumbnailArguments() async throws {
        let input = CJ.object(["slide":.string("p"),"batch":.int(1)])
        let api = SlidesAPI(id:Self.file,scope:"B",input:input,channel:.agent { name,args in
            #expect(args["presentationId"] == .string(Self.file))
            #expect(!String(describing:args).lowercased().contains("notes"))
            switch name {
            case "read_presentation":
                #expect(args["fields"]?.strings == SlidesDeck.identityMask)
                return .object(["content":Self.deck()])
            case "read_slide_page":
                #expect(args["pageId"] == .string("p"))
                #expect(args["fields"]?.strings == SlidesDeck.pageMask)
                return .object(["content":Self.page("p")])
            case "read_slide_page_thumbnail":
                #expect(args["pageId"] == .string("p"))
                #expect(args["thumbnailProperties"]?["thumbnailSize"] == .string("SMALL"))
                return .object(["contentUrl":.string("https://lh3.googleusercontent.com/temporary"),
                                "widthPx":.int(200),"heightPx":.int(120)])
            default: throw ComponentAdapterError.denied
            }
        })
        let detail = try await api.read("page")
        #expect(detail["objects"]?.list.first?["shape"] == .string("box_p"))
        #expect(!String(describing:detail).contains("DO NOT RETURN"))
        let image = try await api.thumbnail(fetch:{ _ in throw ComponentAdapterError.denied },check:{})
        #expect(image == .object(["slide":.string("p"),"width":.int(200),"height":.int(120)]))
    }

    actor Recording {
        var writes = [CJ]()
        func update(_ input: CJ) -> CJ {
            writes.append(input)
            return .object(["presentationId":.string(EcoE06Tests.file),"replies":.array([.object([:])])])
        }
        func deck() -> CJ {
            writes.isEmpty ? EcoE06Tests.deck() : EcoE06Tests.deck("r2",["two","third","p"])
        }
    }

    @Test(arguments:[true,false])
    func verifyOneMutationAndReadBack(agent: Bool) async throws {
        let receipt = Recording()
        let channel: SlidesAPI.Channel
        if agent {
            channel = .agent { name,args in
                #expect(args["presentationId"] == .string(Self.file))
                if name == "read_presentation" { return .object(["content":await receipt.deck()]) }
                guard name == "update_presentation" else { throw ComponentAdapterError.invalid }
                return await receipt.update(.object(args))
            }
        } else {
            channel = .human({ command,path,query in
                guard case .get = command else { throw ComponentAdapterError.invalid }
                #expect(path == [Self.file])
                #expect(query.first?.name == "fields")
                #expect(query.first?.value == SlidesDeck.editMask.joined(separator:","))
                return try Self.response(await receipt.deck())
            },{ body in try Self.response(await receipt.update(body)) })
        }
        let preview = SlidesAPI(id:Self.file,scope:"selected",input:Self.edit("move"),channel:channel)
        let before = try await preview.change(commit:false)
        var fields = Self.edit("move").objectValue ?? [:]
        fields["review"] = before["review"]
        let commit = SlidesAPI(id:Self.file,scope:"selected",input:.object(fields),channel:channel)
        let done = try await commit.change(commit:true)
        #expect(done["status"] == .string("verified"))
        await #expect(throws:ComponentAdapterError.self) { try await commit.change(commit:true) }
        let writes = await receipt.writes
        #expect(writes.count == 1)
        #expect(writes.first?["writeControl"]?["requiredRevisionId"] == .string("r1"))
        #expect(writes.first?["requests"]?.list.count == 1)
    }

    @Test func rejectMalformedAndExpiredThumbnails() async throws {
        let ticket = "https://lh3.googleusercontent.com/synthetic"
        for url in ["https://127.0.0.1/t","https://lh3.googleusercontent.com.evil.invalid/t",
                    "https://lh3.googleusercontent.com/t#redirect","http://lh3.googleusercontent.com/t"] {
            #expect(throws:ComponentAdapterError.self) {
                try SlidesThumbnail(.object(["contentUrl":.string(url),"width":.int(200),"height":.int(100)]),agent:false)
            }
        }
        let api = SlidesAPI(id:Self.file,scope:"B",input:.object(["slide":.string("p")]),channel:.human({ _,path,query in
            if path.count == 1 { return try Self.response(Self.deck()) }
            #expect(path == [Self.file,"pages","p","thumbnail"])
            #expect(query.last?.value == "SMALL")
            return try Self.response(.object(["contentUrl":.string(ticket),"width":.int(200),"height":.int(100)]))
        },{ _ in throw ComponentAdapterError.denied }))
        await #expect(throws:ComponentAdapterError.conflict) {
            try await api.thumbnail(fetch:{ url in
                #expect(url == ticket)
                return try Self.response(.object([:]),403)
            },check:{})
        }
    }

    @Test func denyRemovedOrReadonlyAndBadWireData() throws {
        for code in [400,401,403,404,409,410,429,500,503] {
            #expect(throws:(any Error).self) { try SlidesAPI.decode(Self.response(Self.deck(),code)) }
        }
        let readonly = try SlidesDeck(Self.deck(""),id:Self.file)
        #expect(throws:ComponentAdapterError.denied) {
            try SlidesChange(readonly,input:Self.edit("move"),scope:"selected")
        }
        let deck = try SlidesDeck(Self.deck(),id:Self.file)
        #expect(throws:ComponentAdapterError.self) { try deck.detail(Self.page("two"),slide:"p",batch:1) }
        #expect(throws:ComponentAdapterError.self) { try deck.outline(batch:0) }
        let fill = try SlidesChange(deck,input:Self.edit("fill","box_p","blue"),scope:"selected")
        #expect(fill.requests.first?["updateShapeProperties"]?["fields"] == .string("shapeBackgroundFill"))
        let insert = CJ.object(["kind":.string("add"),"slide":.string(""),"shape":.string(""),
                                "position":.int(2),"value":.string("")])
        let add = try SlidesChange(deck,input:insert,scope:"selected")
        #expect(add.requests.first?["createSlide"]?["insertionIndex"] == .int(1))
        #expect(add.expected[1] == add.slide)
        for mask in [SlidesDeck.editMask,SlidesDeck.outlineMask,SlidesDeck.pageMask] {
            let fields = mask.joined(separator:",")
            #expect(fields.filter({ $0 == "(" }).count == fields.filter({ $0 == ")" }).count)
            #expect(!fields.lowercased().contains("notes"))
        }
    }
}

extension EcoE06Tests {
    @Test func approvalDescribesOnlyTheActualTarget() throws {
        var edit = Self.edit("text","box_p","Brief\n预算").objectValue ?? [:]
        let review = String(repeating:"x",count:44)
        edit["review"] = .string(review)
        let message = try EcoE06.summary(.object(edit),account:"Work",id:Self.file,operation:"commit",agent:true)
        #expect(message.contains("Local Chat"))
        #expect(message.contains("box_p"))
        #expect(message.contains("Brief\\n预算"))
        #expect(!message.contains(review))
        let create = CJ.object(["title":.string("Draft")])
        #expect(throws:ComponentAdapterError.self) {
            try EcoE06.summary(create,account:"Work",id:nil,operation:"create",agent:true)
        }
        #expect(try EcoE06.summary(create,account:"Work",id:nil,operation:"create",agent:false).contains("Draft"))
    }
}
