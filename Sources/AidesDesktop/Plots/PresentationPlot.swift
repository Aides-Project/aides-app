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

struct FormulaLabel: View {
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

/// Restrict the panel to the same installation and page lease, even if
/// its result happens to equal a later one. Preview fixtures never get one.
@MainActor
struct PlotExportLease {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let epoch: UUID
    let session: ChatSession?

    init(workspace: Workspace, client: ComponentClient, binding: ComponentJSON) {
        self.workspace = workspace
        self.client = client
        self.binding = binding
        epoch = client.epoch
        session = ChatSession(workspace)
    }

    var current: Bool {
        guard let session, session == ChatSession(workspace), !workspace.isPreview,
              let id = workspace.currentWorkspaceID, client.catalog?.text("workspaceID") == id.uuidString,
              epoch == client.epoch else { return false }
        return Self.permits(binding, in: client)
    }

    static func permits(_ page: ComponentJSON, in client: ComponentClient) -> Bool {
        guard client.areaEnabled, page.flag("enabled"), client.bindings.contains(page),
              !client.pagePresentation(page).needsReview,
              let connector = client.bindings.first(where: { $0.fieldID == page.text("connector") }),
              connector["selectionRestricted"] == .bool(false),
              client.catalog?.strings("unavailablePages").contains(page.fieldID) == false else { return false }
        return [page, connector].allSatisfy {
            guard let expiry = $0["expires"] else { return true }
            return Double(expiry.intValue ?? 0) > Date.now.timeIntervalSince1970
        }
    }
}

private enum PlotExportKey: EnvironmentKey {
    static let defaultValue: PlotExportLease? = nil
}

extension EnvironmentValues {
    var plotExportLease: PlotExportLease? {
        get { self[PlotExportKey.self] }
        set { self[PlotExportKey.self] = newValue }
    }
}

struct PlotSaveNotice: View {
    let filename: String

    var body: some View {
        let language = DesktopLocalization.shared.language.resolved
        Label(L10n.text("Saved on this Mac  \(filename)", id: "plot.saved", language: language), systemImage: "checkmark")
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            .privacySensitive()
    }
}

struct PresentationPlot: View {
    let title: String
    let data: PlotData
    let preview: Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.plotExportLease) private var lease
    @ViewState private var custom: PlotViewport?
    @ViewState private var selected: Int?
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var savePanel: NSSavePanel?
    @ViewState private var failed = false
    @ViewState private var savedFile: String?
    private var language: AppLanguage { DesktopLocalization.shared.language.resolved }

    private var bounds: PlotViewport { custom ?? PlotViewport(data) }
    private var markers: String { L10n.text("Intersections") }

    var body: some View {
        let viewport = bounds
        let rows = PlotRow.rows(data,intersections:markers)
        let point = selected.flatMap { rows.indices.contains($0) ? rows[$0].point : nil }
        VStack(alignment:.leading,spacing:10) {
            Text(title).desktopUIFont(.headline)
            SettingsPairLayout {
                HStack(spacing: 6) {
                    Button { custom = viewport.zoom(0.5) } label: {
                        Label(L10n.text("Zoom in"), systemImage: "plus.magnifyingglass")
                    }.disabled(viewport.zoom(0.5) == nil).help(L10n.text("Zoom in"))
                    Button { custom = viewport.zoom(2) } label: {
                        Label(L10n.text("Zoom out"), systemImage: "minus.magnifyingglass")
                    }.disabled(viewport.zoom(2) == nil).help(L10n.text("Zoom out"))
                    Button { custom = nil } label: {
                        Label(L10n.text("Reset plot range"), systemImage: "arrow.counterclockwise")
                    }.disabled(custom == nil).help(L10n.text("Reset plot range"))
                }
                .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle())
                if !preview, lease?.current == true {
                    DesktopActionMenu {
                        Button(PlotExportChoice.component.label(png: true, language: language) + "…") { export(png: true) }
                        Button(PlotExportChoice.component.label(png: false, language: language) + "…") { export(png: false) }
                    } label: { Label(L10n.text("Export"), systemImage: "square.and.arrow.up") }
                    .disabled(savePanel != nil)
                    .accessibilityIdentifier("component-plot-export")
                    .background { WorkspaceWindowAnchor(owner: owner) }
                }
            }
            if let savedFile {
                PlotSaveNotice(filename: savedFile)
            } else if failed {
                Text(L10n.text("Could not export the chart. Choose a new filename and try again."))
                    .foregroundStyle(DesktopWarning())
            }
            PlotGraphic(data:data,viewport:viewport,palette:palette,typography:typography,markerLabel:markers,
                        selection:point,height:max(210,typography.uiSize * 17))
                .padding(10).background(palette.surface.color,in:RoundedRectangle(cornerRadius:10))
                .accessibilityElement(children:.ignore).accessibilityLabel(title)
                .accessibilityValue(data.series.map(\.name).joined(separator:", ") + ". " + markers + ": " + viewport.markerCount(data))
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
        }
        .onChange(of:data) { custom = nil; selected = nil; cancelExport() }
        .onChange(of:lease?.epoch) { cancelExport() }
        .onChange(of:lease?.binding) { cancelExport() }
        .onChange(of:preview || lease?.current != true) { if preview || lease?.current != true { cancelExport() } }
        .onDisappear { cancelExport() }
    }

    private func cancelExport() {
        let active = savePanel
        savePanel = nil
        active?.cancel(nil)
        savedFile = nil
        failed = false
    }

    private func export(png: Bool) {
        guard !preview, savePanel == nil, let lease, lease.current, let parent = owner.window,
              parent.isVisible, parent.attachedSheet == nil else { return }
        failed = false
        savedFile = nil
        let markers = self.markers
        let choice = PlotExportChoice.component.file(png: png, language: language)
        let panel = choice.panel()
        let range = bounds
        savePanel = panel
        panel.beginSheetModal(for:parent) { response in
            guard savePanel === panel else { return }
            savePanel = nil
            guard response == .OK, owner.window === parent, let url = panel.url else { return }
            guard parent.isVisible, choice.accepts(url), lease.current else { failed = true; return }
            let graphic = PlotGraphic(data:data,viewport:range,palette:palette,typography:typography,
                                      markerLabel:markers,height:460)
            guard let bytes = png ? PlotExport.png(graphic,title:title) : PlotExport.csv(data) else {
                failed = true
                return
            }
            guard lease.current else { failed = true; return }
            do {
                try PlotExport.write(bytes, to: url)
                savedFile = url.lastPathComponent
            } catch { failed = true }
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
