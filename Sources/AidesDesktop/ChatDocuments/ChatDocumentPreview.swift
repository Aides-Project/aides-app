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
                        Text(fileLabel("Cannot preview this document. The reader may be unavailable, or the file may be protected, damaged or too complex.",
                                       "暂时无法预览。阅读器可能不可用，或文件受保护、已损坏或过于复杂。"))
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
                Text(fileLabel("No slides to display.", "没有可显示的幻灯片。"))
            }
        case .xlsx:
            if let names = data["sheets"]?.arrayValue?.compactMap(\.stringValue),
               let selected = data["sheet"]?.stringValue, let fields = data["cells"]?.arrayValue {
                DesktopPicker(fileLabel("Worksheet", "工作表"), selection: Binding(
                    get: { selected }, set: { sheet = $0 }
                ), options: names.map { DesktopOption($0, $0) })
                Text(fileLabel("Only A1–H20 is shown. Uncalculated formulas show …", "仅预览 A1–H20。未计算公式显示为 …"))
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
                if text.isEmpty { Text(fileLabel("No readable text.", "无可读文字。")) }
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
        fileLabel("Page \(index + 1) of \(count)", "第 \(index + 1) 页，共 \(count) 页")
    }

    private func paging(_ count: Int) -> some View {
        HStack {
            Button(fileLabel("Previous page", "上一页"), systemImage: "chevron.left") { index -= 1 }
                .disabled(index <= 0)
            Text(verbatim: pageLabel(count)).monospacedDigit()
            Button(fileLabel("Next page", "下一页"), systemImage: "chevron.right") { index += 1 }
                .disabled(index >= count - 1)
        }
        .labelStyle(.iconOnly)
    }

    private var magnification: some View {
        HStack {
            Button(fileLabel("Zoom out", "缩小"), systemImage: "minus.magnifyingglass") { zoom -= 0.25 }
                .disabled(zoom <= 0.5)
            Button("\(Int(zoom * 100))%") { zoom = 1 }.help(fileLabel("Fit page", "适合页面"))
            Button(fileLabel("Zoom in", "放大"), systemImage: "plus.magnifyingglass") { zoom += 0.25 }
                .disabled(zoom >= 4)
        }
        .labelStyle(.iconOnly)
    }
}
