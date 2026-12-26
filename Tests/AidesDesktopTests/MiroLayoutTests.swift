import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MiroLayoutTests {
    private let resource = "miro.120.uXjVOabc123="
    private let version = String(repeating:"a",count:64)
    private func item(_ id: Int, _ x: Double, _ y: Double, parent: String = "canvas",
                      frame: Bool = false) -> ComponentJSON {
        .object(["id":.string(String(id)), "title":.string("Private \(id)"), "version":.string(version),
                 "frame":.string(parent), "kind":.string(frame ? "frame" : "sticky_note"),
                 "width":.number(frame ? 1000 : 200),"height":.number(frame ? 1000 : 200),
                 "origin":.string("center"),"relativeTo":.string(parent == "canvas" ? "canvas_center":"parent_top_left"),
                 "x":.number(x),"y":.number(y),"editable":.bool(!frame),"rotation":.number(0)])
    }
    private func data(_ rows: [ComponentJSON]) -> ComponentJSON {
        .object(["items":.array(rows),"team":.string("120"),"board":.string("uXjVOabc123="),
                 "resource":.string(resource),"status":.string("ok"),"boardVersion":.string(version)])
    }

    @Test func arrangeSixAcrossTwoFramesAndLeaveTextAndUnselectedItemsOut() throws {
        let rows = [item(10,0,0,frame:true),item(20,2000,100,frame:true),
                    item(1,-100,0,parent:"10"),item(2,200,20,parent:"10"),item(3,-250,100,parent:"10"),
                    item(4,2100,30,parent:"20"),item(5,1800,50,parent:"20"),item(6,2100,200,parent:"20"),
                    item(7,-25,0,parent:"10")]
        let board = try #require(MiroLayout(data(rows),resource:resource))
        let selected: Set<String> = ["1","2","3","4","5","6"]
        let preview = try #require(board.arrange(selected,.grid))
        #expect(preview.moves.map(\.fieldID) == ["1","2","3","4","5","6"])
        #expect(preview.moves.map { $0.text("frame") } == ["10","10","10","20","20","20"])
        #expect(preview.moves.map { $0["x"] } == [-250,-26,-250,1800,2024,1800].map { .number(Double($0)) })
        #expect(preview.overlaps == ["7"])
        let target = CGRect(x:-251,y:-1,width:2,height:2)
        #expect(board.selection(in:target,frame:"10",tap:true,preview:preview) == ["1"])
        #expect(board.selection(in:target,frame:"10",tap:true) != ["1"])
        #expect(!preview.input.prettyJSON.contains("Private"))
        #expect(preview.moves[4]["fromX"] == rows[6]["x"])
        #expect(preview.moves.allSatisfy { $0.objectValue?.count == 7 })
        #expect(board.arrange(selected,.translate(CGSize(width:500,height:0))) == nil)
        #expect(board.arrange(["2","3"],.left)?.moves.map(\.fieldID) == ["2"])
        #expect(board.arrange(["2","3"],.top)?.moves.map(\.fieldID) == ["3"])
        #expect(board.arrange(["2"],.grid) == nil)
    }

    @Test func partialLockedRotatedMixedAndStaleDataCannotWrite() throws {
        let note = item(1,10,20)
        let delta = MiroLayout.Alignment.translate(.init(width:1,height:0))
        for value in [data([note]).updating("status",.string("partial")),data([note]).updating("boardVersion",nil),
                      data([note.updating("locked",.bool(true))]),data([note.updating("rotation",.number(30))])] {
            let board = try #require(MiroLayout(value,resource:resource))
            #expect(board.arrange(["1"],delta) == nil)
            #expect(board.edit(id:"1",text:"New") == nil)
        }
        #expect(MiroLayout(data([note,note]),resource:resource) == nil)
        #expect(MiroLayout(data([note]),resource:"miro.120.different") == nil)
        let board = try #require(MiroLayout(data((1...9).map { item($0,0,0) }),resource:resource))
        #expect(board.arrange(Set(board.items.map(\.id)),delta) == nil)
        #expect(board.arrange(["1","999"],delta) == nil)
    }

    @Test func createAndEditAreBoundedAndVersioned() throws {
        let board = try #require(MiroLayout(data([item(10,0,0,frame:true),item(2,0,0)]),resource:resource))
        let add = try #require(board.create(frame:"10",center:.zero,shape:"square",text:"你好"))
        #expect(add.input["kind"] == .string("sticky_note"))
        #expect(add.input["boardVersion"] == .string(version))
        #expect(add.overlaps == ["2"])
        #expect(board.create(frame:"10",center:.init(x:401,y:0),shape:"circle",text:"a") == nil)
        #expect(board.create(frame:"10",center:.zero,shape:"script",text:"a") == nil)
        #expect(board.edit(id:"2",text:String(repeating:"中",count:334)) == nil)
        #expect(board.edit(id:"2",text:"\u{0}") == nil)
        #expect(board.edit(id:"2",text:"$state.resource")?.input["text"] == .string("$state.resource"))
    }

    @Test func panZoomSelectionAndFitKeepBoardCoordinates() throws {
        let board = try #require(MiroLayout(data([item(10,0,0,frame:true),item(2,5,10,parent:"10"),
                                            item(3,0,0)]),resource:resource))
        let size = CGSize(width:548,height:548)
        var viewport = MiroViewport()
        viewport.fit(board.items,in:size)
        #expect(viewport.zoom == 0.5)
        viewport.pan(.init(width:50,height:0))
        let center = CGPoint(x:5,y:10)
        let cursor = viewport.screen(center,in:size)
        #expect(cursor == CGPoint(x:326.5,y:279))
        #expect(viewport.board(cursor,in:size) == center)
        let rect = CGRect(origin:center,size:.init(width:5,height:5))
        #expect(board.selection(in:rect,frame:"10",tap:false) == ["2"])
        #expect(board.selection(in:rect,frame:"",tap:false) == ["2","3"])
        #expect(board.selection(in:rect,frame:"",tap:true) == ["3"])
    }
}
