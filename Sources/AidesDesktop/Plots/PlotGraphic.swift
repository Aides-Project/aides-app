import AidesCore
import SwiftUI

/// A native vector drawing of supplied samples. Move boundaries split
/// segments before interpolation. The same graphic backs the PNG export.
struct PlotGraphic: View {
    let data: PlotData
    let viewport: PlotViewport
    let palette: DesktopPalette
    let typography: DesktopTypography
    let markerLabel: String
    var selection: PlotData.Point?
    var height: CGFloat = 270

    private func ink(_ index: Int) -> Color {
        [palette.link,palette.text.color,palette.addition,palette.warning,palette.deletion][index % 5]
    }

    private func stroke(_ index: Int) -> StrokeStyle {
        let patterns: [[CGFloat]] = [[],[8,3],[2,4],[10,4,2,4],[5,4],[12,5],[3,3],[8,3,2,3]]
        return StrokeStyle(lineWidth: palette.increased ? 3 : 2, lineCap: .round,
                           lineJoin:.round, dash:patterns[index % patterns.count])
    }

    private func axes(_ context: inout GraphicsContext, _ canvas: CGRect) {
        var grid = Path()
        for i in 0...4 {
            let t = CGFloat(i)/4
            let x = canvas.minX + t * canvas.width, y = canvas.minY + t * canvas.height
            grid.move(to: CGPoint(x:x, y:canvas.minY))
            grid.addLine(to: CGPoint(x:x, y:canvas.maxY))
            grid.move(to: CGPoint(x:canvas.minX,y:y))
            grid.addLine(to: CGPoint(x:canvas.maxX,y:y))
        }
        context.stroke(grid, with:.color(palette.surface.mix(palette.text, palette.increased ? 0.42 : 0.18).color))
        var axes = Path()
        if viewport.x.contains(0) {
            let x = canvas.minX - canvas.width * viewport.x.lowerBound / (viewport.x.upperBound - viewport.x.lowerBound)
            axes.move(to:CGPoint(x:x,y:canvas.minY))
            axes.addLine(to:CGPoint(x:x,y:canvas.maxY))
        }
        if viewport.y.contains(0) {
            let y = canvas.minY + canvas.height * viewport.y.upperBound / (viewport.y.upperBound - viewport.y.lowerBound)
            axes.move(to:CGPoint(x:canvas.minX,y:y))
            axes.addLine(to:CGPoint(x:canvas.maxX,y:y))
        }
        context.stroke(axes, with:.color(palette.text.color))
    }

    private func render(_ context: inout GraphicsContext, size: CGSize) {
        func ticks(_ axis: ClosedRange<Double>) -> [GraphicsContext.ResolvedText] {
            PlotViewport.ticks(axis).map { label in
                let text = Text(verbatim:label)
                    .font(typography.uiFont(.caption).monospacedDigit()).foregroundColor(palette.text.color)
                return context.resolve(text)
            }
        }
        let xTicks = ticks(viewport.x), yTicks = ticks(viewport.y)
        let width = yTicks.map { $0.measure(in:size).width }.max() ?? 0
        let labelHeight = typography.uiSize + 5
        let box = CGRect(x:width + 12,y:labelHeight/2,width:size.width-width-20,height:size.height-labelHeight*2-8)
        guard box.width > 0, box.height > 0 else { return }
        axes(&context,box)
        let maxX = xTicks.map { $0.measure(in:size).width }.max() ?? 0
        let step = box.width >= 7 * maxX ? 1 : (box.width >= 4 * maxX ? 2 : 4)
        for i in 0...4 {
            let t = CGFloat(i)/4
            context.draw(yTicks[i],at:CGPoint(x:width,y:box.maxY-t*box.height),anchor:.trailing)
            guard i.isMultiple(of:step) else { continue }
            if box.width < 2 * maxX && i != 0 { continue }
            let x = box.minX + t*box.width
            context.draw(xTicks[i],at:CGPoint(x:x,y:box.maxY+10),
                         anchor:i == 0 ? .topLeading : (i == 4 ? .topTrailing : .top))
        }
        func screen(_ point: CGPoint) -> CGPoint {
            CGPoint(x:box.minX + point.x * box.width, y:box.minY + point.y * box.height)
        }
        func inside(_ p: CGPoint) -> Bool { (0...1).contains(p.x) && (0...1).contains(p.y) }
        func dot(_ p: CGPoint, radius: CGFloat) -> Path {
            let center = screen(p)
            return Path(ellipseIn:CGRect(x:center.x-radius,y:center.y-radius,width:radius*2,height:radius*2))
        }
        for (index,item) in data.series.enumerated() {
            var path = Path(), dots = Path()
            let samples = item.points.map(viewport.project)
            for i in samples.indices {
                let p = samples[i]
                let start = i == 0 || item.points[i].move
                let end = i+1 == samples.count || item.points[i+1].move
                if item.style == .scatter || (start && end) {
                    if inside(p) { dots.addPath(dot(p,radius:3)) }
                    continue
                }
                guard !start else { continue }
                let whole = inside(samples[i-1]) && inside(p)
                guard let (a,b) = whole ? (samples[i-1],p) : PlotViewport.clipped(samples[i-1], p) else { continue }
                if startOfRun(i, item) || !inside(samples[i-1]) || path.currentPoint == nil { path.move(to:screen(a)) }
                if item.style == .curve, whole {
                    // Clamped Catmull–Rom control points preserve segment
                    // bounds. Never borrow a tangent across a declared break.
                    let previous = startOfRun(i,item) ? a : samples[i-2]
                    let next = end ? b : samples[i+1]
                    func control(_ from: CGPoint, _ to: CGPoint, _ other: CGPoint) -> CGPoint {
                        func clamp(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat) -> CGFloat {
                            min(max(x,y),max(min(x,y),x+(y-z)/6))
                        }
                        return screen(CGPoint(x:clamp(from.x,to.x,other.x),y:clamp(from.y,to.y,other.y)))
                    }
                    path.addCurve(to:screen(b), control1:control(a,b,previous), control2:control(b,a,next))
                } else {
                    path.addLine(to:screen(b))
                }
            }
            context.stroke(path,with:.color(ink(index)),style:stroke(index))
            context.fill(dots,with:.color(ink(index)))
        }
        for point in data.intersections {
            let p = viewport.project(point)
            guard inside(p) else { continue }
            context.fill(dot(p,radius:5),with:.color(palette.surface.color))
            context.stroke(dot(p,radius:5),with:.color(palette.text.color),lineWidth:2)
            context.fill(dot(p,radius:2),with:.color(palette.link))
        }
        if let selection {
            let p = viewport.project(selection)
            if inside(p) { context.stroke(dot(p,radius:7),with:.color(palette.focus),lineWidth:2) }
        }
    }

    private func startOfRun(_ index: Int, _ item: PlotData.Series) -> Bool {
        index == 1 || item.points[index-1].move
    }

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(verbatim:data.yLabel + " ↑").fixedSize(horizontal:false,vertical:true)
            Canvas { context, size in render(&context,size:size) }
                .frame(height:height)
            Text(verbatim:data.xLabel + " →").fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:.infinity,alignment:.trailing)
            ForEach(data.series.indices,id:\.self) { i in
                let series = data.series[i]
                HStack(spacing:8) {
                    Canvas { context,size in
                        let y = size.height / 2
                        if series.style == .scatter {
                            for x: CGFloat in [3,13,23] {
                                context.fill(Path(ellipseIn:CGRect(x:x,y:y-2,width:4,height:4)),with:.color(ink(i)))
                            }
                        } else {
                            let path = Path { path in
                                path.move(to:CGPoint(x:1,y:y))
                                path.addLine(to:CGPoint(x:size.width-1,y:y))
                            }
                            context.stroke(path,with:.color(ink(i)),style:stroke(i))
                        }
                    }.frame(width:30,height:12)
                    Text(verbatim:series.name).fixedSize(horizontal:false,vertical:true)
                }
            }
            if !data.intersections.isEmpty {
                let visible = data.intersections.filter(viewport.contains)
                HStack(spacing: 6) {
                    Label(markerLabel, systemImage: "circle.circle")
                    Text(verbatim: viewport.markerCount(data))
                }
                .accessibilityElement(children: .combine)
                if (1...4).contains(visible.count) {
                    let xs = PlotViewport.labels(visible.map(\.x),minimum:6)
                    let ys = PlotViewport.labels(visible.map(\.y),minimum:6)
                    Text(verbatim:visible.indices.map { "(\(xs[$0]), \(ys[$0]))" }.joined(separator:"   "))
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
        }
        .font(typography.uiFont(.callout).monospacedDigit())
        .foregroundStyle(palette.text.color)
        .environment(\.layoutDirection,.leftToRight)
    }
}
