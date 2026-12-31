import AidesCore
import SwiftUI

struct MiroCanvas: View {
    let board: MiroLayout
    let frame: String
    let words: MiroWords
    let preview: MiroLayout.Preview?
    let move: ((CGSize) -> Void)?
    @Binding var selection: Set<String>
    @Binding var viewport: MiroViewport
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var before = false
    @ViewState private var mode = "select"
    @ViewState private var size = CGSize.zero
    @GestureState private var drag: DragGesture.Value?
    @GestureState private var pinch: CGFloat = 1
    private var visible: [MiroLayout.Item] { board.visible(in:frame) }

    private var camera: MiroViewport {
        var result = viewport
        result.zoom = max(0.00001,min(8,result.zoom*pinch))
        if mode == "pan", let drag { result.pan(drag.translation) }
        return result
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            ViewThatFits(in:.horizontal) {
                HStack { tools; Spacer(); zoom }.fixedSize(horizontal:true,vertical:false)
                VStack(alignment:.leading) { tools; zoom }
            }
            if preview?.operation == "move" {
                HStack {
                    Text(before ? L10n.text("Original positions", language: words.language)
                        : L10n.text("Proposed positions", language: words.language))
                        .desktopUIFont(.callout,weight:.semibold)
                    Button(before ? L10n.text("Show preview", language: words.language)
                        : L10n.text("Show original", language: words.language)) {
                        before.toggle()
                    }
                }
            }
            Canvas { context,size in
                draw(context,size:size)
            }
            .frame(maxWidth:.infinity).frame(height:360)
            .background(palette.surface.color)
            .clipShape(.rect(cornerRadius:12))
            .overlay { RoundedRectangle(cornerRadius:12).strokeBorder(palette.edge.color) }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance:0).updating($drag) { value,state,_ in state = value }
                .onEnded(finish))
            .simultaneousGesture(MagnifyGesture().updating($pinch) { value,state,_ in state = value.magnification }
                .onEnded { adjust($0.magnification) })
            .onGeometryChange(for:CGSize.self) { $0.size } action: { next in
                if size == .zero { viewport.fit(visible,in:next) }
                size = next
            }
            .focusable()
            .onMoveCommand { direction in
                switch direction {
                case .left: viewport.pan(CGSize(width:40,height:0))
                case .right: viewport.pan(CGSize(width:-40,height:0))
                case .up: viewport.pan(CGSize(width:0,height:40))
                case .down: viewport.pan(CGSize(width:0,height:-40))
                @unknown default: break
                }
            }
            .accessibilityElement(children:.ignore)
            .accessibilityLabel(L10n.text("Board. Use the object list below for individual selection.", language: words.language))
            .accessibilityIdentifier("miro-canvas")
            .accessibilityAdjustableAction { adjust($0 == .increment ? 1.4 : 1/1.4) }
        }
        .onChange(of:preview) { before = false }
        .onChange(of:move == nil) { if $1 && mode == "move" { mode = "select" } }
    }

    private var tools: some View {
        HStack(spacing:4) {
            tool("select",L10n.text("Select", id: "component.miro.selectArea", language: words.language),"rectangle.dashed")
            tool("pan",L10n.text("Pan", id: "component.miro.pan", language: words.language),"hand.raised")
            if move != nil { tool("move",L10n.text("Move",
                id: "component.miro.move", language: words.language),"arrow.up.and.down.and.arrow.left.and.right") }
        }
    }

    private func tool(_ id: String, _ label: String, _ icon: String) -> some View {
        let selected = mode == id
        let shape = RoundedRectangle(cornerRadius:6)
        return Button { mode = id } label: {
            Label(label,systemImage:icon)
                .desktopUIFont(.callout,weight:.medium)
                .padding(.horizontal,8).padding(.vertical,5)
                .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
                .background(selected ? palette.selection.background : .clear,in:shape)
                .overlay {
                    if selected {
                        shape.strokeBorder(palette.focus,lineWidth:palette.increased ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("miro-"+id)
    }

    private var zoom: some View {
        HStack {
            Button(L10n.text("Zoom out", language: words.language),systemImage:"minus.magnifyingglass") { adjust(1/1.4) }
            Text(Double(viewport.zoom).formatted(.percent.locale(words.language.resolved.locale).precision(.fractionLength(0...2)))).monospacedDigit()
            Button(L10n.text("Zoom in", language: words.language),systemImage:"plus.magnifyingglass") { adjust(1.4) }
            Button(L10n.text("Fit board", language: words.language),systemImage:"arrow.up.left.and.arrow.down.right") {
                viewport.fit(visible,in:size)
            }
        }.labelStyle(.iconOnly).buttonStyle(.desktopFlat)
    }

    private func adjust(_ factor: CGFloat) { viewport.zoom = max(0.00001,min(8,viewport.zoom*factor)) }

    private func finish(_ drag: DragGesture.Value) {
        let offset = drag.translation
        switch mode {
        case "pan": viewport.pan(offset)
        case "move":
            move?(CGSize(width:(offset.width/viewport.zoom).rounded(),height:(offset.height/viewport.zoom).rounded()))
        default:
            let start = viewport.board(drag.startLocation,in:size)
            let tap = hypot(offset.width,offset.height) < 4
            let rect = CGRect(origin:start,size:CGSize(width:offset.width/viewport.zoom,height:offset.height/viewport.zoom))
                .standardized.insetBy(dx:-1/viewport.zoom,dy:-1/viewport.zoom)
            let hit = board.selection(in:rect,frame:frame,tap:tap,preview:before ? nil : preview)
            if tap && !hit.isEmpty { selection.formSymmetricDifference(hit) }
            else { selection = hit }
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize) {
        let camera = camera
        let items = visible
        var index = Dictionary(uniqueKeysWithValues:items.map { ($0.id,camera.screen($0.center,in:size)) })
        let changes = before ? [] : preview?.moves ?? []
        for row in changes {
            guard case .number(let x) = row["x"], case .number(let y) = row["y"] else { continue }
            index[row.fieldID] = camera.screen(CGPoint(x:x,y:y),in:size)
        }
        for item in items where item.isFrame { draw(item,context,camera,size,at:index[item.id]) }
        for link in board.connectors {
            guard let a = index[link.text("start")], let b = index[link.text("end")] else { continue }
            let layer = context
            var path = Path()
            path.move(to:a)
            let mid = (a.x+b.x)/2
            switch link.text("shape") {
            case "curved":
                path.addCurve(to:b,control1:CGPoint(x:mid,y:a.y),control2:CGPoint(x:mid,y:b.y))
            case "elbowed":
                path.addLines([CGPoint(x:mid,y:a.y),CGPoint(x:mid,y:b.y),b])
            default: path.addLine(to:b)
            }
            layer.stroke(path,with:.color(palette.secondary.color),lineWidth:1.5)
        }

        let layer = context
        let targets = preview?.operation == "create" ? [preview?.input ?? .null] : changes
        for row in targets {
            guard case .number(let x) = row["x"], case .number(let y) = row["y"] else { continue }
            let point = camera.screen(board.byID[row.fieldID]?.center ?? CGPoint(x:x,y:y),in:size)
            let box = board.byID[row.fieldID]?.size ?? .init(width:200,height:200)
            let w = box.width*camera.zoom, h = box.height*camera.zoom
            let path = Path(CGRect(x:point.x-w/2,y:point.y-h/2,width:w,height:h))
            highlight(path,in:layer,width:1.5,dash:[5,3])
        }
        for item in items where !item.isFrame { draw(item,context,camera,size,at:index[item.id]) }
        if mode == "select", let drag {
            let rect = CGRect(origin:drag.startLocation,size:drag.translation).standardized
            highlight(Path(rect),in:layer,width:1.5)
        }
    }

    // The board can contain any author-supplied color, including the focus hue.
    // Keep the edge legible without covering the contents of the marquee.
    private func highlight(_ path: Path, in context: GraphicsContext, width: CGFloat, dash: [CGFloat] = []) {
        let line = palette.increased ? width + 1 : width
        context.stroke(path,with:.color(palette.surface.color),style:StrokeStyle(lineWidth:line + 3,dash:dash))
        context.stroke(path,with:.color(palette.focus),style:StrokeStyle(lineWidth:line,dash:dash))
    }

    private func draw(_ item: MiroLayout.Item, _ original: GraphicsContext, _ camera: MiroViewport, _ size: CGSize, at location: CGPoint?) {
        var context = original
        guard var point = location else { return }
        let selected = selection.contains(item.id)
        if selected, mode == "move", let drag { point.x += drag.translation.width; point.y += drag.translation.height }
        let w = item.size.width*camera.zoom, h = item.size.height*camera.zoom
        let radius = hypot(w,h)/2
        guard point.x + radius >= 0, point.x - radius <= size.width,
              point.y + radius >= 0, point.y - radius <= size.height else { return }
        context.translateBy(x:point.x,y:point.y)
        context.rotate(by:.degrees(item.rotation))
        let box = CGRect(x:-w/2,y:-h/2,width:w,height:h)
        let outline: Path
        switch item.row.text("shape") {
        case "circle","ellipse": outline = Path(ellipseIn:box)
        case "triangle","rhombus":
            var path = Path()
            let triangle = item.row.text("shape") == "triangle"
            path.move(to:.init(x:0,y:-h/2))
            path.addLine(to:.init(x:w/2,y:triangle ? h/2 : 0))
            if !triangle { path.addLine(to:.init(x:0,y:h/2)) }
            path.addLine(to:.init(x:-w/2,y:triangle ? h/2 : 0))
            path.closeSubpath()
            outline = path
        default: outline = Path(roundedRect:box,cornerRadius:min(5,w/10,h/10))
        }
        let color = item.row.text("color")
        // These colors belong to the authored document, independent of desktop appearance.
        let rgb = UInt32(color.dropFirst(),radix:16) ?? (item.row.text("kind") == "sticky_note" ? 0xfff9b1 : 0xcedefc)
        let r = Double(rgb >> 16 & 255)/255, g = Double(rgb >> 8 & 255)/255, b = Double(rgb & 255)/255
        let fill = DesktopPalette.RGB(r,g,b)
        // Frames can overlap. Keep underlying frame labels and selection outlines visible.
        context.fill(outline,with:.color(item.isFrame ? palette.text.color.opacity(0.035) : fill.color))
        if selected {
            highlight(outline,in:context,width:3)
        } else {
            context.stroke(outline,with:.color(palette.secondary.color),lineWidth:1)
        }
        guard w > 24, h > 16 else { return }
        let ink: Color = item.isFrame ? palette.text.color :
            (fill.contrast(with:.init(0,0,0)) >= fill.contrast(with:.init(1,1,1)) ? .black : .white)
        let title = (item.row.flag("locked") ? "🔒 " : "") + (item.title.isEmpty ? "#"+item.id : item.title)
        if item.isFrame {
            let text = Text(verbatim:title).font(typography.uiFont(.caption,weight:.medium)).foregroundColor(ink)
            context.draw(text,in:CGRect(x:box.minX,y:box.minY-20,width:w,height:18))
        } else {
            context.clip(to:outline)
            let area = box.insetBy(dx:min(8,w*0.075),dy:min(8,h*0.075))
            let pointSize = min(typography.uiSize,max(9,w/5))
            let text = Text(verbatim:String(title.prefix(120))).font(.system(size:pointSize)).foregroundColor(ink)
            let height = min(area.height,context.resolve(text).measure(in:area.size).height)
            context.draw(text,in:CGRect(x:area.minX,y:-height/2,width:area.width,height:height))
        }
    }
}
