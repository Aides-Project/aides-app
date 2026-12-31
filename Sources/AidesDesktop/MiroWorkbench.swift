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
                Text(L10n.text("Check the text and coordinates. Keep each item inside its frame and change at least one value.", language: words.language))
                    .foregroundStyle(DesktopWarning())
            }
            if let preview = session.preview { comparison(preview) }
        }
        .buttonStyle(.desktopFlat)
        .onChange(of:selection) { reset() }
    }

    @ViewBuilder private var header: some View {
        Text(verbatim:board.name).desktopUIFont(.headline)
        NativePanelFact(L10n.text("Updated", id: "component.miro.updated", language: words.language), board.asOf)
        DesktopPicker(L10n.text("Frame", id: "component.miro.frame", language: words.language), selection: Binding(
            get: { session.frame }, set: { session.choose(frame: $0) }), options: [
                DesktopOption("", L10n.text("All frames", language: words.language)),
                DesktopOption("canvas", L10n.text("Top level", language: words.language))
            ] + board.items.filter(\.isFrame).map { DesktopOption($0.id, $0.title.isEmpty ? "#" + $0.id : $0.title, detail: $0.title.isEmpty ? nil : "#" + $0.id) })
        if board.partial {
            Text(L10n.text("Incomplete board. Refresh before editing.", language: words.language))
                .foregroundStyle(DesktopWarning())
        } else if session.operations.count == 1 {
            Text(L10n.text("Read only. Enable editing in Area settings.", language: words.language))
        }
    }

    private var surface: some View {
        let handle: ((CGSize) -> Void)? = canMove && session.preview == nil ? { self.move($0) } : nil
        return MiroCanvas(board:board,frame:session.frame,words:words,preview:session.preview,
                          move:handle,selection:$selection,viewport:$viewport)
    }

    @ViewBuilder private var selectionInfo: some View {
        NativePanelActions {
            Text(L10n.plural("component.miro.selected", count: selection.count, language: words.language)).monospacedDigit()
            if !selection.isEmpty {
                Button(L10n.text("Clear selection", id: "component.miro.clear", language: words.language)) { selection = [] }
            }
        }
        if visible.isEmpty {
            if !board.partial { Text(L10n.text("No sticky notes or shapes here.", language: words.language))
                .foregroundStyle(DesktopSecondary()) }
        } else {
            Text(L10n.text("Click to toggle items or drag to select. Choose up to eight unlocked, unrotated objects per edit.", language: words.language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            objects
        }
        if selected.count == 1, let item = selected.first {
            Text(verbatim:item.title).fixedSize(horizontal:false,vertical:true)
            if !item.writable { Label(L10n.text("Read only", id: "component.miro.readOnly", language: words.language), systemImage: "lock") }
            details(item)
            if let context = session.links, let target = context.destination(item.row.text("link")) {
                ServiceLinkButton(context:context,target:target)
            }
        }
    }

    private func details(_ item: MiroLayout.Item) -> some View {
        let row = item.row
        let origin = item.frame == "canvas" ? L10n.text("Board center", language: words.language)
            : L10n.text("Frame top left", language: words.language)
        let local = [row["localX"],row["localY"]].compactMap { $0?.printable }.joined(separator:", ")
        return DisclosureGroup(L10n.text("Object details", language: words.language)) {
            VStack(alignment: .leading, spacing: 4) {
                NativePanelFact("ID", item.id)
                NativePanelFact(L10n.text("Frame", id: "component.miro.frame", language: words.language), item.frame)
                NativePanelFact(origin, "(\(local))")
                let locale = words.language.resolved.locale
                NativePanelFact(L10n.text("Size", language: words.language), "\(Double(item.size.width).formatted(.number.locale(locale))) × \(Double(item.size.height).formatted(.number.locale(locale)))")
            }
        }
    }

    private var objects: some View {
        DisclosureGroup(L10n.text("Objects and connectors", language: words.language)) {
            LazyVStack(alignment:.leading,spacing:6) {
                ForEach(visible) { item in
                    Toggle(isOn:Binding(get:{ selection.contains(item.id) },set:{ checked in
                        if checked { selection.insert(item.id) } else { selection.remove(item.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                if !item.writable { Label(L10n.text("Read only",
                                    id: "component.miro.readOnly", language: words.language), systemImage: "lock") }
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
            Button(L10n.text("Add object", language: words.language)) {
                reset()
                editor = "create"
                setCenter(board.byID[frame]?.center ?? viewport.center)
            }
            .disabled(board.byID[frame]?.row.flag("locked") == true)
        }
        if session.operations.contains("edit"), writable, let item = selected.first, selection.count == 1 {
            Button(L10n.text("Edit text", id: "component.miro.editText", language: words.language)) {
                reset()
                editor = "edit"
                text = item.title
            }
        }
        if canMove {
            Button(L10n.text("Move by…", language: words.language)) { reset(); editor = "move"; x = "0"; y = "0" }
            if selection.count > 1 {
                Button(L10n.text("Two columns", language: words.language)) { arrange(.grid) }.accessibilityIdentifier("miro-grid")
                Button(L10n.text("Align left", language: words.language)) { arrange(.left) }
                Button(L10n.text("Align top", language: words.language)) { arrange(.top) }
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
                DesktopPicker(L10n.text("Object", id: "component.miro.object", language: words.language), selection: $shape, options: [
                    .init("square", L10n.text("Sticky note", language: words.language)),
                    .init("rectangle", L10n.text("Rectangle", language: words.language)),
                    .init("circle", L10n.text("Circle", language: words.language)),
                    .init("triangle", L10n.text("Triangle", language: words.language)),
                    .init("rhombus", L10n.text("Diamond", id: "component.miro.diamond", language: words.language))
                ])
            }
            if editor != "edit" {
                Text(editor == "move" ? L10n.text("Offset from current positions", language: words.language) :
                        L10n.text("Center on the board", language: words.language))
                if editor == "create" { NativePanelFact(L10n.text("Frame", id: "component.miro.frame", language: words.language), frame) }
                HStack {
                    Text("X")
                    TextField("X",text:$x).desktopInput()
                    Text("Y")
                    TextField("Y",text:$y).desktopInput()
                }
                if editor == "create" {
                    Button(L10n.text("Use center of visible area", language: words.language)) { setCenter(viewport.center) }
                }
            }
            if editor != "move" {
                TextField(L10n.text("Plain text", language: words.language),text:$text,axis:.vertical).lineLimit(2...8)
                    .desktopInput(.multiline)
                Text(L10n.text("\(text.utf8.count.formatted(.number.locale(words.language.resolved.locale))) / 1000 bytes",
                    id: "component.miro.textBytes", language: words.language)).desktopUIFont(.caption)
            }
            NativePanelActions {
                Button(L10n.text("Preview", id: "component.miro.preview", language: words.language)) {
                    if editor == "edit", let id = selection.first {
                        stage(board.edit(id:id,text:text))
                    } else if let x = Double(x), let y = Double(y), x.isFinite, y.isFinite {
                        if editor == "create" {
                            stage(board.create(frame:frame,center:CGPoint(x:x,y:y),shape:shape,text:text))
                        } else { stage(board.arrange(selection,.translate(CGSize(width:x,height:y)))) }
                    } else { stage(nil) }
                }
                Button(L10n.text("Cancel", language: words.language),action:reset)
            }
        }.onChange(of:[text,x,y,shape]) { session.stage(nil); problem = false }
    }

    private func comparison(_ preview: MiroLayout.Preview) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Divider()
            Text(verbatim: board.name).desktopUIFont(.headline)
            NativePanelFact(L10n.text("Team and board", id: "component.miro.teamAndBoard", language: words.language), board.resource)
            if preview.operation == "move" {
                Text(L10n.text("Only positions change. Coordinates are relative to the board.", language: words.language))
                ForEach(preview.moves,id:\.fieldID) { row in
                    Text(verbatim: board.byID[row.fieldID]?.title ?? "")
                    NativePanelFact(L10n.text("Frame", id: "component.miro.frame", language: words.language), row.text("frame"))
                    NativePanelFact("#" + row.fieldID,
                                    coordinates(row,"fromX","fromY")+" → "+coordinates(row,"x","y")).monospacedDigit()
                }
            } else {
                if preview.operation == "edit" {
                    Text(L10n.text("Replace text and remove rich formatting", language: words.language))
                    Text(verbatim:board.byID[preview.input.fieldID]?.title ?? "").foregroundStyle(DesktopSecondary())
                } else {
                    NativePanelFact(L10n.text("Frame", id: "component.miro.frame", language: words.language), frame)
                    NativePanelFact(L10n.text("Coordinates", language: words.language), coordinates(preview.input,"x","y"))
                }
                Text(verbatim:"→ "+preview.input.text("text"))
            }
            if !preview.overlaps.isEmpty {
                Text(L10n.text("Possible overlap with \(preview.overlaps.joined(separator: ", "))",
                    id: "component.miro.overlaps", language: words.language))
                    .foregroundStyle(DesktopWarning())
            }
            Text(L10n.text("Board collaborators can see changes and may be notified. Concurrent edits may conflict. A batch can stop after some items change.", language: words.language))
                .desktopUIFont(.callout)
            NativePanelActions {
                Button(L10n.text("Review changes", id: "component.miro.reviewChanges", language: words.language),action:session.submit)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("miro-review")
                if editor.isEmpty { Button(L10n.text("Cancel", language: words.language),action:reset) }
            }
        }
    }

    private func coordinates(_ row: ComponentJSON, _ x: String, _ y: String) -> String {
        "("+(row[x]?.printable ?? "")+", "+(row[y]?.printable ?? "")+")"
    }
}
