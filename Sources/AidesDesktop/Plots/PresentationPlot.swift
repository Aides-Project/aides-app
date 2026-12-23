import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A result is always scoped to the operation that produced it. Preview
/// fixtures never dispatch an operation or write a file.
struct PlotProjection: View {
    let title: String
    let node: ComponentJSON
    let data: [String:ComponentJSON]
    let result: ComponentJSON?
    let resultAction: String?
    let preview: Bool

    var value: ComponentJSON? {
        guard let key = node["fields"]?.arrayValue?.first?.stringValue else { return nil }
        if let id = node["action"]?.stringValue {
            return preview ? data[id]?[key] : (resultAction == id ? result?[key] : nil)
        }
        return node["source"]?.stringValue.flatMap { data[$0]?[key] }
    }

    var body: some View {
        if let value {
            if node["type"] == .string("plot"), let chart = try? PlotData(value) {
                PresentationPlot(title:title,data:chart,preview:preview)
            } else if node["type"] == .string("formula"), let formula = try? DisplayFormula(value) {
                FormulaLabel(title:title,formula:formula)
            } else {
                Text(L10n.text("Unsupported chart or formula.")).foregroundStyle(DesktopWarning())
            }
        }
    }
}

private struct FormulaLabel: View {
    let title: String
    let formula: DisplayFormula
    @Environment(\.desktopTypography) private var typography

    private var display: AttributedString {
        var text = AttributedString()
        for run in formula.runs {
            var part = AttributedString(run.text)
            let level = CGFloat(max(-3,min(3,run.script)))
            let size = typography.contentSize * 1.15
            part.font = .system(size:max(10,size * pow(0.8,abs(level))),design:.serif)
            part.baselineOffset = level * size * 0.4
            text += part
        }
        return text
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(title).desktopUIFont(.headline)
            Text(display).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                .environment(\.layoutDirection,.leftToRight)
                .accessibilityLabel(Text(verbatim:formula.source))
        }
    }
}

struct PresentationPlot: View {
    let title: String
    let data: PlotData
    let preview: Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @ViewState private var custom: PlotViewport?
    @ViewState private var selected: Int?
    @ViewState private var savePanel: NSSavePanel?
    @ViewState private var failed = false

    private var bounds: PlotViewport { custom ?? PlotViewport(data) }
    private var markers: String { L10n.text("Intersections") }

    var body: some View {
        let viewport = bounds
        let rows = PlotRow.rows(data,intersections:markers)
        let point = selected.flatMap { rows.indices.contains($0) ? rows[$0].point : nil }
        VStack(alignment:.leading,spacing:10) {
            Text(title).desktopUIFont(.headline)
            HStack(spacing:6) {
                Button { custom = viewport.zoom(0.5) } label: {
                    Label(L10n.text("Zoom in"),systemImage:"plus.magnifyingglass")
                }.disabled(viewport.zoom(0.5) == nil)
                Button { custom = viewport.zoom(2) } label: {
                    Label(L10n.text("Zoom out"),systemImage:"minus.magnifyingglass")
                }.disabled(viewport.zoom(2) == nil)
                Button { custom = nil } label: {
                    Label(L10n.text("Reset plot range"),systemImage:"arrow.counterclockwise")
                }.disabled(custom == nil)
                Spacer(minLength:4)
                if !preview {
                    Menu {
                        Button(L10n.text("Export chart as PNG…")) { export(png:true) }
                        Button(L10n.text("Export all data as CSV…")) { export(png:false) }
                    } label: { Label(L10n.text("Export"),systemImage:"square.and.arrow.up") }
                        .disabled(savePanel != nil).fixedSize()
                }
            }.labelStyle(.iconOnly).buttonStyle(.desktopFlat)
            PlotGraphic(data:data,viewport:viewport,palette:palette,typography:typography,markerLabel:markers,
                        selection:point,height:max(210,typography.uiSize * 17))
                .padding(10).background(palette.surface.color,in:RoundedRectangle(cornerRadius:10))
                .accessibilityElement(children:.ignore).accessibilityLabel(title)
                .accessibilityValue(data.series.map(\.name).joined(separator:", ") + ". " + markers + ": " + String(data.intersections.count))
                .accessibilityHint(L10n.text("Expand the data table to inspect all coordinates."))
            DisclosureGroup(L10n.text("Axis ranges")) {
                PlotRangeForm(viewport:viewport) { custom = $0 }.id(viewport.values)
            }
            DisclosureGroup(L10n.text("Data table")) {
                Table(rows,selection:$selected) {
                    TableColumn(L10n.text("Series")) { row in
                        Text(verbatim:row.series).help(row.series)
                    }
                    TableColumn(data.xLabel) { row in
                        Text(verbatim:String(row.point.x)).monospacedDigit()
                    }
                    TableColumn(data.yLabel) { row in
                        Text(verbatim:String(row.point.y)).monospacedDigit()
                    }
                }.desktopUIFont(.body).frame(height:typography.uiSize * 16)
            }
            if failed {
                Text(L10n.text("Could not export the chart. Choose a new filename and try again."))
                    .foregroundStyle(DesktopWarning())
            }
        }
        .onChange(of:data) { custom = nil; selected = nil; cancelExport() }
        .onDisappear { cancelExport() }
    }

    private func cancelExport() {
        let active = savePanel
        savePanel = nil
        active?.cancel(nil)
        failed = false
    }

    private func export(png: Bool) {
        guard !preview, savePanel == nil else { return }
        failed = false
        let panel = NSSavePanel()
        savePanel = panel
        panel.allowedContentTypes = png ? [.png] : [.commaSeparatedText]
        panel.nameFieldStringValue = png ? "Chart.png" : "Data.csv"
        panel.begin { response in
            guard savePanel === panel else { return }
            savePanel = nil
            guard response == .OK, let url = panel.url else { return }
            let graphic = PlotGraphic(data:data,viewport:bounds,palette:palette,typography:typography,
                                      markerLabel:markers,height:460)
            guard let bytes = png ? PlotExport.png(graphic,title:title) : PlotExport.csv(data) else {
                failed = true
                return
            }
            do { try PlotExport.write(bytes,to:url) }
            catch { failed = true }
        }
    }
}

private struct PlotRangeForm: View {
    @ViewState private var fields: [String]
    let apply: (PlotViewport) -> Void

    init(viewport: PlotViewport, apply: @escaping (PlotViewport) -> Void) {
        _fields = ViewState(initialValue:viewport.values.map { String($0) })
        self.apply = apply
    }

    private var draft: PlotViewport? {
        let numbers = fields.compactMap { Double($0) }
        guard numbers.count == 4 else { return nil }
        return PlotViewport(numbers[0],numbers[1],numbers[2],numbers[3])
    }

    var body: some View {
        let labels = [L10n.text("Minimum x"),L10n.text("Maximum x"),L10n.text("Minimum y"),L10n.text("Maximum y")]
        VStack(alignment:.leading,spacing:8) {
            ForEach(labels.indices,id:\.self) { i in
                TextField("",text:$fields[i]).desktopInput(label:labels[i])
            }
            if let draft {
                Button(L10n.text("Apply ranges")) { apply(draft) }.buttonStyle(.desktopFlat)
            } else {
                Text(L10n.text("Use increasing ranges at least 1e−9 wide, within ±1e12."))
                    .foregroundStyle(DesktopWarning())
            }
        }
    }
}
