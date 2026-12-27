import AidesCore
import SwiftUI

struct MiroWorkbench: View {
    let session: MiroSession
    let board: MiroLayout
    let words: MiroWords
    @ViewState private var viewport = MiroViewport()
    @ViewState private var selection: Set<String> = []
    @ViewState private var editor = ""
    @ViewState private var text = ""
    @ViewState private var x = "0"
    @ViewState private var y = "0"
    @ViewState private var shape = "square"
    @ViewState private var problem = false

    private var selected: [MiroLayout.Item] { board.items.filter { selection.contains($0.id) } }
    private var frame: String { session.frame.isEmpty ? "canvas" : session.frame }
    private var writable: Bool { (1...8).contains(selection.count) && selected.allSatisfy(\.writable) }
    private var canMove: Bool { !board.partial && session.operations.contains("move") && writable }
    private var visible: [MiroLayout.Item] { board.visible(in:session.frame).filter { !$0.isFrame } }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            header
            surface
            selectionInfo
            if !board.partial { actions }
            if !editor.isEmpty { fields }
            if problem {
                Text(words("Check the text and coordinates. Keep each item inside its frame and change at least one value.",
                           "请检查文本和坐标。对象须留在原画框内，且至少更改一个值。"))
                    .foregroundStyle(DesktopWarning())
            }
            if let preview = session.preview { comparison(preview) }
        }
        .buttonStyle(.desktopFlat)
        .onChange(of:selection) { reset() }
    }

    @ViewBuilder private var header: some View {
        Text(verbatim:board.name).desktopUIFont(.headline)
        NativePanelFact(words("Updated","更新时间"), board.asOf)
        DesktopPicker(words("Frame","画框"), selection: Binding(
            get: { session.frame }, set: { session.choose(frame: $0) }), options: [
                DesktopOption("", words("All frames","全部画框")),
                DesktopOption("canvas", words("Top level","顶层画布"))
            ] + board.items.filter(\.isFrame).map { DesktopOption($0.id, $0.title.isEmpty ? "#" + $0.id : $0.title, detail: $0.title.isEmpty ? nil : "#" + $0.id) })
        if board.partial {
            Text(words("Incomplete board. Refresh before editing.","白板内容不完整，请刷新后再编辑。"))
                .foregroundStyle(DesktopWarning())
        } else if session.operations.count == 1 {
            Text(words("Read only. Enable editing in Area settings.","当前只读，可在领域设置中启用编辑。"))
        }
    }

    private var surface: some View {
        let handle: ((CGSize) -> Void)? = canMove && session.preview == nil ? { self.move($0) } : nil
        return MiroCanvas(board:board,frame:session.frame,words:words,preview:session.preview,
                          move:handle,selection:$selection,viewport:$viewport)
    }

    @ViewBuilder private var selectionInfo: some View {
        NativePanelActions {
            Text(words("\(selection.count) selected","已选 \(selection.count) 项")).monospacedDigit()
            if !selection.isEmpty {
                Button(words("Clear selection","清除选择")) { selection = [] }
            }
        }
        if visible.isEmpty {
            if !board.partial { Text(words("No sticky notes or shapes here.","此处没有便签或图形。")).foregroundStyle(DesktopSecondary()) }
        } else {
            Text(words("Click to toggle items or drag to select. Choose up to eight unlocked, unrotated objects per edit.",
                       "点按切换选择，或拖动框选。一次最多编辑八个未锁定且未旋转的对象。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            objects
        }
        if selected.count == 1, let item = selected.first {
            Text(verbatim:item.title).fixedSize(horizontal:false,vertical:true)
            if !item.writable { Label(words("Read only","只读"), systemImage: "lock") }
            details(item)
            if let context = session.links, let target = context.destination(item.row.text("link")) {
                ServiceLinkButton(context:context,target:target)
            }
        }
    }

    private func details(_ item: MiroLayout.Item) -> some View {
        let row = item.row
        let origin = item.frame == "canvas" ? words("Board center","白板中心") : words("Frame top left","画框左上角")
        let local = [row["localX"],row["localY"]].compactMap { $0?.printable }.joined(separator:", ")
        return DisclosureGroup(words("Object details","对象详情")) {
            VStack(alignment: .leading, spacing: 4) {
                NativePanelFact("ID", item.id)
                NativePanelFact(words("Frame","画框"), item.frame)
                NativePanelFact(origin, "(\(local))")
                NativePanelFact(words("Size","尺寸"), "\(item.size.width.formatted()) × \(item.size.height.formatted())")
            }
        }
    }

    private var objects: some View {
        DisclosureGroup(words("Objects and connectors","对象与连线")) {
            LazyVStack(alignment:.leading,spacing:6) {
                ForEach(visible) { item in
                    Toggle(isOn:Binding(get:{ selection.contains(item.id) },set:{ checked in
                        if checked { selection.insert(item.id) } else { selection.remove(item.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                if !item.writable { Label(words("Read only","只读"), systemImage: "lock") }
                                Text(verbatim: "#" + item.id)
                            }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        }
                    }.toggleStyle(.checkbox)
                }
                ForEach(board.connectors,id:\.fieldID) { link in
                    if isVisible(link.text("start")) && isVisible(link.text("end")) {
                        NativePanelFact("#" + link.fieldID, link.text("start")+" → "+link.text("end"))
                    }
                }
            }
        }
    }

    private func isVisible(_ id: String) -> Bool {
        guard let item = board.byID[id] else { return false }
        return session.frame.isEmpty || item.frame == frame || item.id == frame
    }

    @ViewBuilder private var actions: some View {
        NativePanelActions { tools }
    }

    @ViewBuilder private var tools: some View {
        if session.operations.contains("create") {
            Button(words("Add object","新增对象")) {
                reset()
                editor = "create"
                setCenter(board.byID[frame]?.center ?? viewport.center)
            }
            .disabled(board.byID[frame]?.row.flag("locked") == true)
        }
        if session.operations.contains("edit"), writable, let item = selected.first, selection.count == 1 {
            Button(words("Edit text","编辑文本")) {
                reset()
                editor = "edit"
                text = item.title
            }
        }
        if canMove {
            Button(words("Move by…","移动距离…")) { reset(); editor = "move"; x = "0"; y = "0" }
            if selection.count > 1 {
                Button(words("Two columns","两列排列")) { arrange(.grid) }.accessibilityIdentifier("miro-grid")
                Button(words("Align left","左对齐")) { arrange(.left) }
                Button(words("Align top","顶部对齐")) { arrange(.top) }
            }
        }
    }

    private func setCenter(_ point: CGPoint) {
        x = String(Double(point.x.rounded()))
        y = String(Double(point.y.rounded()))
    }

    private func reset() {
        problem = false
        editor = ""
        text = ""
        session.stage(nil)
    }

    private func move(_ delta: CGSize) { arrange(.translate(delta)) }

    private func arrange(_ alignment: MiroLayout.Alignment) {
        reset()
        stage(board.arrange(selection,alignment))
    }

    private func stage(_ preview: MiroLayout.Preview?) {
        problem = preview == nil
        session.stage(preview)
    }

    private var fields: some View {
        VStack(alignment:.leading,spacing:8) {
            if editor == "create" {
                DesktopPicker(words("Object","对象"), selection: $shape, options: [
                    .init("square", words("Sticky note","便签")),
                    .init("rectangle", words("Rectangle","矩形")),
                    .init("circle", words("Circle","圆形")),
                    .init("triangle", words("Triangle","三角形")),
                    .init("rhombus", words("Diamond","菱形"))
                ])
            }
            if editor != "edit" {
                Text(editor == "move" ? words("Offset from current positions","相对当前位置的偏移量") :
                        words("Center on the board","白板中心坐标"))
                if editor == "create" { NativePanelFact(words("Frame","画框"), frame) }
                HStack {
                    Text("X")
                    TextField("X",text:$x).desktopInput()
                    Text("Y")
                    TextField("Y",text:$y).desktopInput()
                }
                if editor == "create" {
                    Button(words("Use center of visible area","使用当前视野中心")) { setCenter(viewport.center) }
                }
            }
            if editor != "move" {
                TextField(words("Plain text","纯文本"),text:$text,axis:.vertical).lineLimit(2...8)
                    .desktopInput(.multiline)
                Text(words("\(text.utf8.count) / 1000 bytes","\(text.utf8.count) / 1000 字节")).desktopUIFont(.caption)
            }
            NativePanelActions {
                Button(words("Preview","预览")) {
                    if editor == "edit", let id = selection.first {
                        stage(board.edit(id:id,text:text))
                    } else if let x = Double(x), let y = Double(y), x.isFinite, y.isFinite {
                        if editor == "create" {
                            stage(board.create(frame:frame,center:CGPoint(x:x,y:y),shape:shape,text:text))
                        } else { stage(board.arrange(selection,.translate(CGSize(width:x,height:y)))) }
                    } else { stage(nil) }
                }
                Button(words("Cancel","取消"),action:reset)
            }
        }.onChange(of:[text,x,y,shape]) { session.stage(nil); problem = false }
    }

    private func comparison(_ preview: MiroLayout.Preview) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Divider()
            Text(verbatim: board.name).desktopUIFont(.headline)
            NativePanelFact(words("Team and board","团队与白板"), board.resource)
            if preview.operation == "move" {
                Text(words("Only positions change. Coordinates are relative to the board.","仅更改位置，使用白板坐标。"))
                ForEach(preview.moves,id:\.fieldID) { row in
                    Text(verbatim: board.byID[row.fieldID]?.title ?? "")
                    NativePanelFact(words("Frame","画框"), row.text("frame"))
                    NativePanelFact("#" + row.fieldID,
                                    coordinates(row,"fromX","fromY")+" → "+coordinates(row,"x","y")).monospacedDigit()
                }
            } else {
                if preview.operation == "edit" {
                    Text(words("Replace text and remove rich formatting","替换文本并移除富文本格式"))
                    Text(verbatim:board.byID[preview.input.fieldID]?.title ?? "").foregroundStyle(DesktopSecondary())
                } else {
                    NativePanelFact(words("Frame","画框"), frame)
                    NativePanelFact(words("Coordinates","坐标"), coordinates(preview.input,"x","y"))
                }
                Text(verbatim:"→ "+preview.input.text("text"))
            }
            if !preview.overlaps.isEmpty {
                Text(words("Possible overlap with ","可能重叠的对象 ") + preview.overlaps.joined(separator:", "))
                    .foregroundStyle(DesktopWarning())
            }
            Text(words("Board collaborators can see changes and may be notified. Concurrent edits may conflict. A batch can stop after some items change.",
                       "白板协作者可见更改，可能收到通知。并发编辑可能冲突，批量操作可能只完成部分项目。"))
                .desktopUIFont(.callout)
            NativePanelActions {
                Button(words("Review changes","审核更改"),action:session.submit)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("miro-review")
                if editor.isEmpty { Button(words("Cancel","取消"),action:reset) }
            }
        }
    }

    private func coordinates(_ row: ComponentJSON, _ x: String, _ y: String) -> String {
        "("+(row[x]?.printable ?? "")+", "+(row[y]?.printable ?? "")+")"
    }
}
