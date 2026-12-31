import AidesCore
import SwiftUI

/// Transient state confined to a single chat block revision. Never contains
/// a filename, data, URL or grant. A new page starts at its own origin.
@MainActor
final class DocumentBookmark {
    var page = 0 { didSet { if page != oldValue { offset = .zero } } }
    var sheet: String? { didSet { if sheet != oldValue { offset = .zero } } }
    var zoom: CGFloat = 1
    var offset: CGPoint = .zero
}

/// Read-only projections. No automatic links, selection menu, execution,
/// web view or system document opener (including for linked Office objects).
struct ChatDocumentPreview: View {
    @Environment(\.desktopPalette) private var palette
    let document: ChatDocument

    let bookmark: DocumentBookmark
    @ViewState private var index: Int
    @ViewState private var zoom: CGFloat
    @ViewState private var sheet: String?
    @ViewState private var scroll: ScrollPosition

    init(document: ChatDocument, bookmark: DocumentBookmark = DocumentBookmark()) {
        self.document = document
        self.bookmark = bookmark
        _index = ViewState(initialValue: bookmark.page)
        _zoom = ViewState(initialValue: bookmark.zoom)
        _sheet = ViewState(initialValue: bookmark.sheet)
        _scroll = ViewState(initialValue: ScrollPosition(point: bookmark.offset))
    }

    @ViewState private var result: ChatDocumentWorker.Result?
    @ViewState private var failed = false
    @ViewState private var retry = 0

    var body: some View {
        Group {
            switch document.content {
            case let .text(pages, code):
                pagesView(pages, code: code)
            case .table(let rows):
                table(rows)
            case let .inspected(format, data):
                VStack(alignment: .leading) {
                    if failed {
                        Text(L10n.text("Cannot preview this document. The reader may be unavailable, or the file may be protected, damaged or too complex."))
                        Button(L10n.text("Retry")) { retry += 1 }
                    } else if let result {
                        projection(result, as: format)
                    } else { ProgressView().controlSize(.small) }
                }
                .task(id: Request(sheet: sheet, retry: retry, page: format == .pdf ? index + 1 : 1)) {
                    result = nil
                    failed = false
                    do {
                        let output = try await ChatDocumentWorker.read(data, as: format, page: index + 1, sheet: sheet)
                        try Task.checkCancellation()
                        result = output
                    } catch { if !Task.isCancelled { failed = true } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .textSelection(.disabled)
        .onChange(of: zoom) { bookmark.zoom = zoom }
        .onChange(of: index) { bookmark.page = index; scroll.scrollTo(point: .zero) }
        .onChange(of: sheet) { bookmark.sheet = sheet; scroll.scrollTo(point: .zero) }
        .onDisappear { result = nil }
    }

    private struct Request: Equatable { let sheet: String?; let retry: Int; let page: Int }

    @ViewBuilder private func projection(_ result: ChatDocumentWorker.Result, as format: ChatDocumentWorker.Format) -> some View {
        let data = result.metadata
        switch format {
        case .pdf:
            if let pages = data["pages"]?.intValue, data["page"]?.intValue == index + 1,
               let bitmap = Self.image(result) {
                ViewThatFits(in: .horizontal) {
                    HStack { paging(pages); Spacer(); magnification }
                    VStack(alignment: .leading) { paging(pages); magnification }
                }
                GeometryReader { geo in
                    let ratio = min(geo.size.width / CGFloat(bitmap.width), geo.size.height / CGFloat(bitmap.height))
                    ScrollView([.vertical, .horizontal]) {
                        Image(bitmap, scale: 1, label: Text(verbatim: document.name + "\n" + pageLabel(pages)))
                            .resizable()
                            .frame(width: CGFloat(bitmap.width) * ratio * zoom,
                                   height: CGFloat(bitmap.height) * ratio * zoom)
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                    .scrollPosition($scroll)
                    .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }, action: remember)
                    .id(index)
                }
            }
        case .docx:
            if let text = data["text"]?.stringValue { pagesView(ChatDocument.pages(text), code: false) }
        case .pptx:
            if let slides = data["slides"]?.arrayValue, slides.indices.contains(index) {
                paging(slides.count)
                let words = slides[index]["shapes"]?.arrayValue?.compactMap { $0["text"]?.stringValue }
                    .filter { !$0.isEmpty }.joined(separator: "\n\n") ?? ""
                plain(words, code: false)
            } else {
                Text(L10n.text("No slides to display."))
            }
        case .xlsx:
            if let names = data["sheets"]?.arrayValue?.compactMap(\.stringValue),
               let selected = data["sheet"]?.stringValue, let fields = data["cells"]?.arrayValue {
                DesktopPicker(L10n.text("Worksheet"), selection: Binding(
                    get: { selected }, set: { sheet = $0 }
                ), options: names.map { DesktopOption($0, $0) })
                Text(L10n.text("Only A1–H20 is shown. Uncalculated formulas show …"))
                    .desktopUIFont(.caption)
                table(Self.sheetRows(fields))
            }
        }
    }

    static func sheetRows(_ fields: [ComponentJSON]) -> [[String]] {
        var cells = [String: String]()
        for field in fields {
            guard let address = field["address"]?.stringValue else { continue }
            cells[address] = field["status"]?.stringValue == "pending" ? "…" : field["value"]?.stringValue
        }
        let columns = Array("ABCDEFGH").map(String.init)
        return [[""] + columns] + (1...20).map { row in
            [String(row)] + columns.map { cells[$0 + String(row)] ?? "" }
        }
    }

    private static func image(_ result: ChatDocumentWorker.Result) -> CGImage? {
        guard let w = result.metadata["width"]?.intValue, let h = result.metadata["height"]?.intValue,
              let provider = CGDataProvider(data: result.pixels as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * w,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private func table(_ rows: [[String]]) -> some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(rows.indices, id: \.self) { row in
                    HStack(alignment: .top, spacing: 1) {
                        ForEach(rows[row].indices, id: \.self) { column in
                            Text(verbatim: rows[row][column])
                                .desktopContentFont()
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 140, alignment: .leading)
                                .padding(6)
                                .background(row == 0 ? palette.hover.background : palette.shade.color)
                        }
                    }
                }
            }
        }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }, action: remember)
    }

    private func remember(_ previous: CGPoint, _ next: CGPoint) {
        if scroll.isPositionedByUser && bookmark.page == index && bookmark.sheet == sheet {
            bookmark.offset = next
        }
    }

    private func plain(_ text: String, code: Bool) -> some View {
        ScrollView(code ? [.vertical, .horizontal] : .vertical) {
            Group {
                if text.isEmpty { Text(L10n.text("No readable text.")) }
                else if code { Text(verbatim: text).desktopCodeFont() }
                else { Text(verbatim: text).desktopContentFont() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }, action: remember)
        .id(index)
    }

    private func pagesView(_ pages: [String], code: Bool) -> some View {
        VStack(alignment: .leading) {
            if pages.count > 1 { paging(pages.count) }
            if pages.indices.contains(index) { plain(pages[index], code: code) }
        }
    }

    private func pageLabel(_ count: Int) -> String {
        L10n.text("Page \(index + 1) of \(count)")
    }

    private func paging(_ count: Int) -> some View {
        HStack {
            Button(L10n.text("Previous page"), systemImage: "chevron.backward") { index -= 1 }
                .disabled(index <= 0)
            Text(verbatim: pageLabel(count)).monospacedDigit()
            Button(L10n.text("Next page"), systemImage: "chevron.forward") { index += 1 }
                .disabled(index >= count - 1)
        }
        .labelStyle(.iconOnly)
    }

    private var magnification: some View {
        HStack {
            Button(L10n.text("Zoom out"), systemImage: "minus.magnifyingglass") { zoom -= 0.25 }
                .disabled(zoom <= 0.5)
            Button(Double(zoom).formatted(.percent.locale(L10n.locale).precision(.fractionLength(0)))) { zoom = 1 }.help(L10n.text("Fit page"))
            Button(L10n.text("Zoom in"), systemImage: "plus.magnifyingglass") { zoom += 0.25 }
                .disabled(zoom >= 4)
        }
        .labelStyle(.iconOnly)
    }
}
